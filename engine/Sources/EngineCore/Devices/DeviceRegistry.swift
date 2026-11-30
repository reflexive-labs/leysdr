// SPDX-License-Identifier: GPL-3.0-or-later

// DefaultDeviceRegistry: discovers RTL-SDR and HackRF radios by polling, hosts file playback devices, and
// hands out stable DeviceIDs keyed by USB identity so replugs keep their id.

import Foundation
import Logging
import Synchronization

/// Fan-out of `DeviceEvent`s to every `events()` subscriber. Mutex-guarded so `events()` can be
/// called from any context (the protocol makes it non-async); the lock is never held across calls.
final class DeviceEventHub: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<DeviceEvent>.Continuation]>([:])

    func subscribe() -> AsyncStream<DeviceEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DeviceEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.continuations.withLock { $0.removeValue(forKey: id) }
        }
        continuations.withLock { $0[id] = continuation }
        return stream
    }

    func publish(_ event: DeviceEvent) {
        let targets = continuations.withLock { Array($0.values) }
        for c in targets { c.yield(event) }
    }

    func finishAll() {
        let targets = continuations.withLock { all in
            defer { all.removeAll() }
            return Array(all.values)
        }
        for c in targets { c.finish() }
    }
}

/// Registry-side hooks every hosted virtual device implements: the registry assigns the stable id,
/// records externally decided `.inUse`/`.available` state and installs the state-change hook.
package protocol VirtualDevice: RadioDevice {
    func assignID(_ id: DeviceID)
    func setState(_ state: DeviceState)
    func setOnStateChange(_ hook: (@Sendable (DeviceState) -> Void)?)
}

/// Persisted identity → DeviceID map (JSON object of `"serial|manufacturer|product[#n]": "dev_..."`).
struct DeviceIDMap: Codable {
    var ids: [String: DeviceID] = [:]
}

/// The engine's device registry. Polls `RTLSDRDevice.enumerate` every `pollIntervalMs` while
/// started, hosts `FilePlaybackDevice`s, and publishes `arrived` / `removed` / `changed`.
///
/// Identity: a device key is `(serial, manufacturer, product)`. Two dongles with identical strings
/// (Nooelec's `00000001`) are disambiguated by enumeration order (`#1`, `#2`, ...) and flagged with
/// `features["serial_collision"] = true` — their ids are stable only while both stay plugged in.
package actor DefaultDeviceRegistry: DeviceRegistry {
    private struct Entry {
        var descriptor: DeviceDescriptor
        var device: any RadioDevice
        /// librtlsdr USB index while an RTL-SDR is attached; nil for every other driver.
        var rtlIndex: UInt32?
        /// Stable libhackrf serial while a HackRF is attached; nil for other device kinds.
        var hackrfSerial: String? = nil
        var key: String
        /// How a hosted virtual device arrived; nil for a dongle in this machine's port, which
        /// nobody attached.
        var origin: VirtualDeviceOrigin?
        /// The dongle is claimed by another program (its probe `rtlsdr_open` failed): reported
        /// `.inUse` with feature `held_externally`, re-probed with backoff until it opens.
        var heldExternally = false
        /// Failures to answer since the last successful open (`noteFailure`); the entry goes
        /// `.notAnswering` at `notAnsweringAfter`. A re-enumeration is a new entry, so it starts
        /// from zero.
        var failures = 0
        /// A dongle whose capture lost it while it stayed listed (its stream died, or a rebind
        /// failed): the poll mints a fresh device for it after the backoff and announces it as
        /// arrived, so the capture rebinds onto a new handle. Never set for a NOT_ANSWERING one.
        var awaitingRevive = false

        var isPhysical: Bool { rtlIndex != nil || hackrfSerial != nil }
        var isVirtual: Bool { !isPhysical }
    }

    package let persistPath: String?
    package let pollIntervalMs: Int
    /// Whether the registry looks for USB dongles at all. Off, it hosts only what is attached to
    /// it (file devices, rtl_tcp servers): a daemon that must see nothing but its test radios.
    package let enumerateHardware: Bool
    /// Who holds a radio's USB interface, by serial and driver (`USBHolder.lookup`); asked each
    /// time a probe or an open finds the radio held. Tests inject their own.
    private let holderLookup: @Sendable (_ serial: String, _ driver: String) -> USBHolder?

    private let hub = DeviceEventHub()
    /// Every write bumps `tableGeneration`, which is how `poll` knows the table it diffed against
    /// is the table it is about to overwrite.
    private var entries: [DeviceID: Entry] = [:] {
        didSet { tableGeneration &+= 1 }
    }
    /// Count of writes to `entries`. Only `poll` reads it: it enumerates off the actor, so an
    /// attach, detach or claim can land while it is suspended.
    private var tableGeneration: UInt64 = 0
    private var idMap = DeviceIDMap()
    private var pollTask: Task<Void, Never>?
    private var started = false
    private var reportedMissingBackends = false
    /// Hosted rtl_tcp devices with a reconnect attempt in flight (one per device at a time, so a
    /// poll never stacks attempts behind a 5 s connect timeout).
    private var reconnecting: Set<DeviceID> = []
    /// Devices with a reconnect attempt in flight (test hook).
    var reconnectingIDs: Set<DeviceID> { reconnecting }
    private static let logger = Logger(label: "leyline.registry")

    /// Poll counter; probe backoff deadlines are expressed in polls so tests can drive them.
    private var pollTick = 0
    /// Per-dongle re-probe schedule while another program holds it: the poll at which the next
    /// `rtlsdr_open` may be tried and the current delay (ms), doubling from `probeBackoffMinMs` to
    /// `probeBackoffMaxMs`. A failed open makes librtlsdr print to stderr, so once a second is too often.
    private var probeBackoff: [DeviceID: (retryAtTick: Int, delayMs: Int)] = [:]
    package static let probeBackoffMinMs = 2_000
    package static let probeBackoffMaxMs = 60_000
    /// Consecutive failures to answer after which a device is left alone until it re-enumerates
    /// (docs/dev/engine-internals.md, "A radio that stops answering").
    package static let notAnsweringAfter = 3

    /// - Parameters:
    ///   - persistPath: JSON file that keeps the identity → id map across daemon restarts. nil = memory only.
    ///   - pollIntervalMs: hot-plug enumeration period (docs: 1 s while idle).
    ///   - enumerateHardware: false never runs the enumeration loop and makes `poll` skip the USB
    ///     pass; the machine's radios stay invisible to this daemon and are never opened.
    ///   - holderLookup: names who holds a radio that is held; nil asks the IORegistry when
    ///     hardware is enumerated and nobody otherwise, so a hermetic daemon never looks.
    package init(persistPath: String? = nil, pollIntervalMs: Int = 1000, enumerateHardware: Bool = true,
                 holderLookup: (@Sendable (_ serial: String, _ driver: String) -> USBHolder?)? = nil) {
        self.persistPath = persistPath
        self.pollIntervalMs = max(10, pollIntervalMs)
        self.enumerateHardware = enumerateHardware
        self.holderLookup = holderLookup ?? (enumerateHardware ? { USBHolder.lookup(serial: $0, driver: $1) } : { _, _ in nil })
        if let p = persistPath, let data = FileManager.default.contents(atPath: p),
           let map = try? JSONDecoder().decode(DeviceIDMap.self, from: data) {
            idMap = map
        }
    }

    // MARK: Identity

    static func identityKey(serial: String, manufacturer: String, product: String) -> String {
        "\(serial)|\(manufacturer)|\(product)"
    }

    /// Identity of a hosted virtual device: its driver and the address it names, with the model left
    /// out. An rtl_tcp endpoint the daemon has not reached yet reports a placeholder tuner in its
    /// model and the real one once the socket opens, and both are the one radio at the one address.
    static func virtualIdentityKey(serial: String, driver: String) -> String {
        "\(serial)|\(driver)"
    }

    static func hackrfIdentityKey(serial: String) -> String { "\(serial)|hackrf" }

    /// Returns the stable id for a key, minting and persisting one on first sight.
    private func stableID(for key: String) -> DeviceID {
        if let id = idMap.ids[key] { return id }
        let id = DeviceID()
        idMap.ids[key] = id
        persist()
        return id
    }

    private func persist() {
        guard let p = persistPath else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(idMap) {
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: p).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: p), options: .atomic)
        }
    }

    // MARK: DeviceRegistry

    package var devices: [DeviceDescriptor] {
        entries.values.map(\.descriptor).sorted { $0.id.string < $1.id.string }
    }

    package func device(id: DeviceID) -> (any RadioDevice)? { entries[id]?.device }

    package nonisolated func events() -> AsyncStream<DeviceEvent> { hub.subscribe() }

    private func publish(_ event: DeviceEvent) { hub.publish(event) }

    // MARK: File devices

    /// Hosts a `FilePlaybackDevice` for `path`. The id is stable per absolute path. Attaching a path
    /// that is already attached returns the existing descriptor.
    package func attachFileDevice(path: String, loop: Bool) throws -> DeviceDescriptor {
        try attachFileDevice(path: path, loop: loop, realtime: true)
    }

    /// `attachFileDevice` with pacing control (`realtime: false` is for tests and internal tooling).
    package func attachFileDevice(path: String, loop: Bool, realtime: Bool) throws -> DeviceDescriptor {
        let device = try FilePlaybackDevice(path: path, loop: loop, realtime: realtime)
        let provisional = device.descriptor
        let key = DefaultDeviceRegistry.identityKey(serial: provisional.serial, manufacturer: "file", product: provisional.model)
        if let existing = entries.values.first(where: { $0.key == key && $0.isVirtual }) {
            return existing.descriptor
        }
        let id = stableID(for: key)
        device.assignID(id)
        device.setOnStateChange { [weak self] state in
            guard let self else { return }
            // Fired from the playback thread at EOF; hop to the actor to publish.
            Task { await self.deviceStateChanged(id: id, state: state) }
        }
        let descriptor = device.descriptor
        entries[id] = Entry(descriptor: descriptor, device: device, rtlIndex: nil, key: key, origin: .client)
        publish(.arrived(descriptor))
        return descriptor
    }

    /// Whether `id` names a hosted virtual device rather than a dongle in this machine's port
    /// (no physical-driver identity). A file the daemon plays and a radio served by rtl_tcp are both hosted and
    /// both leave the same way; a dongle leaves when someone pulls it. Non-mutating, so callers can
    /// reject a request before touching any capture.
    package func isDetachableVirtualDevice(id: DeviceID) -> Bool {
        guard let entry = entries[id] else { return false }
        return entry.isVirtual
    }

    /// How a hosted virtual device arrived, or nil for an id that is not hosted (a dongle, or no
    /// such device). A caller deciding whether a client may detach it needs both this and
    /// `isDetachableVirtualDevice`.
    package func virtualDeviceOrigin(id: DeviceID) -> VirtualDeviceOrigin? {
        guard let entry = entries[id], entry.isVirtual else { return nil }
        return entry.origin
    }

    /// Detaches any hosted virtual device (file playback or `attachVirtualDevice`).
    package func detachVirtualDevice(id: DeviceID) async throws {
        guard let entry = entries[id], entry.isVirtual else { throw EngineError.deviceNotFound(id.string) }
        entries[id] = nil
        await entry.device.close()
        publish(.removed(id))
    }

    // MARK: Virtual devices

    /// Hosts any non-USB `RadioDevice` (e.g. `RTLTCPDevice`). Identity is the driver and the address
    /// in the device's own descriptor, so an endpoint hosted before it could be reached and the same
    /// endpoint once it answers are one device; the stable id is minted from that. Devices conforming to
    /// `VirtualDevice` get the registry id assigned and the state-change hook installed so their
    /// own `.disconnected` transitions publish `changed` like an unplug. `origin` records who asked
    /// for it; a client attaching an endpoint the operator's flag already hosts takes ownership of
    /// it, so the radio stays when the flag goes.
    package func attachVirtualDevice(_ device: any RadioDevice, origin: VirtualDeviceOrigin = .client) async throws -> VirtualAttachment {
        let provisional = device.descriptor
        let key = DefaultDeviceRegistry.virtualIdentityKey(serial: provisional.serial, driver: provisional.driver)
        if let (id, existing) = entries.first(where: { $0.value.key == key && $0.value.isVirtual }) {
            // Callers open before attaching, so a second instance of the same identity arrives with a
            // live socket and a reader thread that nothing else holds a reference to: close it here.
            if !(existing.device === device) { await device.close() }
            if origin == .client { claimVirtualDevice(id: id) }
            return VirtualAttachment(descriptor: existing.descriptor, alreadyHosted: true)
        }
        let id = stableID(for: key)
        if let v = device as? VirtualDevice {
            v.assignID(id)
            v.setOnStateChange { [weak self] state in
                guard let self else { return }
                // Fired from the device's I/O thread; hop to the actor to publish.
                Task { await self.deviceStateChanged(id: id, state: state) }
            }
        }
        let descriptor = device.descriptor
        entries[id] = Entry(descriptor: descriptor, device: device, rtlIndex: nil, key: key, origin: origin)
        publish(.arrived(descriptor))
        return VirtualAttachment(descriptor: descriptor, alreadyHosted: false)
    }

    /// Records that a client now owns a hosted virtual device the operator's command line brought
    /// up, so it stays when the flag goes and the client may detach it. Anything else -- a dongle, a
    /// device a client already owns -- is unchanged.
    package func claimVirtualDevice(id: DeviceID) {
        guard let entry = entries[id], entry.isVirtual, entry.origin == .operatorFlag else { return }
        entries[id]?.origin = .client
    }

    /// Records a state flip reported by a device (e.g. file playback reaching EOF → `.disconnected`).
    /// The entry stays so `device(id:)` keeps returning the same instance until it is detached.
    ///
    /// A dongle's stream that dies while it stays listed (`rtlsdr_read_async` returning on its own,
    /// libusb -4 or -5) is a failure to answer: it counts, and the poll revives the dongle after
    /// the backoff so its capture rebinds, until the count says to leave it alone. An unplugged
    /// dongle's stream dies the same way and the next poll removes it, which ends the count.
    func deviceStateChanged(id: DeviceID, state: DeviceState) {
        guard var entry = entries[id], entry.descriptor.state != state,
              entry.descriptor.state != .notAnswering else { return }
        entry.descriptor.state = state
        entries[id] = entry
        publish(.changed(entry.descriptor))
        if state == .disconnected, entry.isPhysical {
            noteFailure(id: id, reason: "its stream stopped", revive: true)
        }
    }

    /// Marks a device `.inUse` (a capture holds it) or back to `.available`; publishes `changed`
    /// and returns the descriptor as it now stands.
    ///
    /// A capture marks the device in use once it has opened it, and an open device knows more than
    /// the listing may: a dongle first seen while another program held it was listed with no tuner
    /// and no gain table, and `RTLSDRDevice.open` reads both from the handle. So the descriptor is
    /// taken again from the device here, keeping only what the registry itself decides
    /// (`serial_collision`), and a client sees the real gain table the moment the capture starts.
    /// The same open proves another program's hold is over, so the external-hold flag and its
    /// re-probe schedule are cleared too, and the log says the dongle is available again, as a
    /// re-probe that finds it free does.
    @discardableResult
    package func markInUse(id: DeviceID, _ inUse: Bool) throws -> DeviceDescriptor {
        guard var entry = entries[id] else { throw EngineError.deviceNotFound(id.string) }
        guard entry.descriptor.state != .disconnected else { throw EngineError.deviceDetached(id.string) }
        // Letting go of a radio that has stopped answering leaves it NOT_ANSWERING: only a
        // re-enumeration or a successful open says otherwise.
        if !inUse, entry.descriptor.state == .notAnswering { return entry.descriptor }
        let state: DeviceState = inUse ? .inUse : .available
        let releasingHold = entry.heldExternally
        // An open is the success that ends a run of failures to answer.
        if inUse {
            entry.failures = 0
            entry.awaitingRevive = false
        }
        var d = entry.device.descriptor
        d.id = id
        d.state = state
        d.features["held_externally"] = nil
        Self.clearHolder(&d)
        if let collided = entry.descriptor.features["serial_collision"] { d.features["serial_collision"] = collided }
        guard d != entry.descriptor || releasingHold else { return entry.descriptor }
        if releasingHold {
            DefaultDeviceRegistry.logger.info("radio \(d.serial) (\(d.model)) is available again: a capture opened it")
        }
        entry.descriptor = d
        entry.heldExternally = false
        probeBackoff[id] = nil
        entries[id] = entry
        Self.setState(state, on: entry.device)
        publish(.changed(d))
        return d
    }

    /// Records the registry's decision on the device object itself, for the kinds that keep one.
    private static func setState(_ state: DeviceState, on device: any RadioDevice) {
        if let v = device as? VirtualDevice { v.setState(state) }
        if let r = device as? RTLSDRDevice { r.setState(state) }
        if let h = device as? HackRFDevice { h.setState(state) }
    }

    // MARK: Radios that stop answering

    /// The sentence a NOT_ANSWERING device carries in `stateDetail`: what happened and what to do.
    package static func notAnsweringDetail(_ d: DeviceDescriptor) -> String {
        let name = d.model.isEmpty ? "The radio" : d.model
        if d.driver == RTLTCPDevice.driverName {
            return "\(name) is not answering: check the rtl_tcp server, then detach it and attach it again"
        }
        return "\(name) is not answering: unplug it and plug it back in, ideally into a port on the back of the Mac"
    }

    /// Counts one failure of a device to answer: an open that failed for any reason but another
    /// program's claim, USB descriptors that could not be read, a stream that died under a capture,
    /// a rebind that did not take. The `notAnsweringAfter`th in a row since the last successful
    /// open makes it NOT_ANSWERING. `revive` asks the poll to give a listed dongle's capture
    /// another rebind after the backoff; each one that fails counts here, so the retries are
    /// bounded. Returns whether the device is now NOT_ANSWERING.
    @discardableResult
    package func noteFailure(id: DeviceID, reason: String, revive: Bool = false) -> Bool {
        guard var entry = entries[id] else { return false }
        if entry.descriptor.state == .notAnswering { return true }
        entry.failures += 1
        if revive, entry.rtlIndex != nil { entry.awaitingRevive = true }
        entries[id] = entry
        if revive, entry.rtlIndex != nil { _ = scheduleReprobe(id: id) }
        if entry.failures >= Self.notAnsweringAfter {
            markNotAnswering(id: id, reason: reason)
            return true
        }
        let d = entry.descriptor
        DefaultDeviceRegistry.logger.info(
            "radio \(d.serial) (\(d.model)) did not answer: \(reason) (\(entry.failures) of \(Self.notAnsweringAfter) before the daemon leaves it alone)")
        return false
    }

    /// Leaves a device alone until it re-enumerates: state NOT_ANSWERING with the sentence that
    /// says so, no probe opens, no rebinds. Logged once, here. The capture stall check calls it
    /// directly when the one reopen it allows does not bring the stream back.
    package func markNotAnswering(id: DeviceID, reason: String) {
        guard var entry = entries[id], entry.descriptor.state != .notAnswering else { return }
        var d = entry.descriptor
        d.state = .notAnswering
        d.features["held_externally"] = nil
        Self.clearHolder(&d)
        d.stateDetail = Self.notAnsweringDetail(d)
        entry.descriptor = d
        entry.heldExternally = false
        entry.awaitingRevive = false
        entry.failures = max(entry.failures, Self.notAnsweringAfter)
        entries[id] = entry
        probeBackoff[id] = nil
        Self.setState(.notAnswering, on: entry.device)
        DefaultDeviceRegistry.logger.warning(
            "radio \(d.serial) (\(d.model)) is not answering (\(reason)); the daemon will not open it again until it is unplugged and plugged back in")
        publish(.changed(d))
    }

    /// A listed dongle whose capture lost it gets a fresh device object, announced as arrived, so
    /// the session rebinds the capture onto a new handle and the dead one is closed (the capture
    /// engine closes a device it is rebound away from). The cached probe is kept: nothing is
    /// opened here.
    private func revive(id: DeviceID, entry: inout Entry, index: UInt32, collided: Bool) {
        guard let old = entry.device as? RTLSDRDevice else { return }
        var probe = old.probe
        probe.index = index
        let fresh = RTLSDRDevice(probe: probe, id: id)
        fresh.setOnStateChange { [weak self] state in
            guard let self else { return }
            Task { await self.deviceStateChanged(id: id, state: state) }
        }
        var d = fresh.descriptor
        d.features["serial_collision"] = .flag(collided)
        entry.device = fresh
        entry.rtlIndex = index
        entry.descriptor = d
        entry.heldExternally = false
        entry.awaitingRevive = false
        entries[id] = entry
        DefaultDeviceRegistry.logger.info(
            "radio \(d.serial) (\(d.model)) is still listed after its capture lost it; rebinding the capture to a new handle (\(entry.failures) of \(Self.notAnsweringAfter) failures)")
        publish(.arrived(d))
    }

    // MARK: Hot-plug polling

    /// Starts the enumeration loop (one pass immediately, then every `pollIntervalMs`), unless
    /// hardware enumeration is off, in which case the registry only hosts what is attached to it.
    package func start() {
        guard !started else { return }
        started = true
        guard enumerateHardware else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                try? await Task.sleep(nanoseconds: UInt64(self.pollIntervalMs) * 1_000_000)
            }
        }
    }

    /// Stops polling and ends every `events()` subscription; hosted devices stay registered.
    /// Finishing the streams is the shutdown contract: a consumer may wait for its stream to end
    /// rather than relying on its own task being cancelled.
    package func stop() {
        pollTask?.cancel()
        pollTask = nil
        started = false
        hub.finishAll()
    }

    /// One enumeration pass: diff librtlsdr and libhackrf discovery against known radios. The per-device
    /// `rtlsdr_open` probe (tuner type, gain table) runs only for identities never probed
    /// successfully: known dongles keep their cached probe, so idle dongles are not re-initialised
    /// every second and the poll never contends with a capture's own open. A dongle whose probe
    /// open fails (another program holds it) is reported `.inUse` and re-probed with backoff.
    /// With hardware enumeration off the pass only reconnects remotes: a `--no-hardware` daemon,
    /// or a test that drives `poll` itself, never lists or opens the machine's radios.
    package func poll() async {
        guard enumerateHardware else {
            reconnectDisconnectedRemotes()
            return
        }
        if !reportedMissingBackends {
            reportedMissingBackends = true
            if !RTLSDRDevice.backendAvailable {
                let detail = RTLSDRDevice.backendLoadError ?? "library not found"
                DefaultDeviceRegistry.logger.info(
                    "RTL-SDR backend unavailable (\(detail)); continuing without local RTL-SDR hardware")
            }
            if !HackRFDevice.backendAvailable {
                let detail = HackRFDevice.backendLoadError ?? "library not found"
                DefaultDeviceRegistry.logger.info(
                    "HackRF backend unavailable (\(detail)); continuing without local HackRF hardware")
            }
        }
        let gate = advanceTickAndProbeGate()
        let hackrfGate = hackrfProbeGate()
        let claimed = Set(entries.values.compactMap { e -> UInt32? in
            e.descriptor.state == .inUse && !e.heldExternally ? e.rtlIndex : nil
        })
        let claimedHackRF = Set(entries.values.compactMap { e -> String? in
            e.descriptor.state == .inUse && !e.heldExternally ? e.hackrfSerial : nil
        })
        // libusb enumeration plus a probe `rtlsdr_open` blocks for hundreds of milliseconds, and
        // every caller of the registry queues behind the actor while it runs, so it goes off-actor
        // and only the diff comes back here.
        do {
            // An empty probe list is not a neutral pass: `applyProbes` reads it as every dongle
            // unplugged. A failed enumeration therefore leaves the known set untouched until the
            // next tick rather than announcing a device-loss storm.
            let generation = tableGeneration
            let probes = try await BlockingWork.run {
                let rtl = RTLSDRDevice.backendAvailable
                    ? RTLSDRDevice.enumerate(claimed: claimed, shouldOpen: gate) : []
                let hackrf = HackRFDevice.backendAvailable
                    ? try HackRFDevice.enumerate(claimed: claimedHackRF, shouldOpen: hackrfGate) : []
                return (rtl, hackrf)
            }
            // Someone attached, detached or claimed a device while the enumeration ran, so these
            // probes describe a table that no longer exists and `applyProbes` would diff them
            // against the wrong one -- announcing a removal for a dongle that just arrived, say.
            // Dropping the pass costs a second.
            if tableGeneration == generation {
                applyProbes(probes.0)
                applyHackRFProbes(probes.1)
            }
        } catch {
            DefaultDeviceRegistry.logger.warning("device enumeration failed (\(error)); keeping the known dongles until the next poll")
        }
        reconnectDisconnectedRemotes()
    }

    /// Advances the poll counter and returns the predicate `enumerate` uses to decide which
    /// dongles may be opened for a probe this pass: not one of ours, not already probed, and not
    /// inside a backoff window after a failed open. The decision is per dongle, keyed by identity
    /// *and* USB index, so two dongles sharing a serial (`#n` collision keys) are gated on their
    /// own state: a held sibling inside its backoff never shadows the other one, and a probe with
    /// no matching entry (a new device) may always open. Split from `poll` so tests can drive it.
    func advanceTickAndProbeGate() -> @Sendable (RTLSDRProbe) -> Bool {
        pollTick += 1
        var skip = Set<String>()
        for (id, e) in entries {
            guard let index = e.rtlIndex else { continue }
            let base = DefaultDeviceRegistry.identityBase(of: e.key)
            let rtl = e.device as? RTLSDRDevice
            let closed: Bool
            if e.descriptor.state == .notAnswering || e.awaitingRevive {
                // Left alone until it re-enumerates, or waiting for its capture's rebind, which is
                // the open that counts.
                closed = true
            } else if e.descriptor.state == .inUse && !e.heldExternally {
                closed = true
            } else if let backoff = probeBackoff[id] {
                // Held by another program, or its last open failed: on the backoff schedule.
                closed = pollTick < backoff.retryAtTick
            } else {
                closed = rtl.map { DefaultDeviceRegistry.isProbed($0.probe) } ?? false
            }
            if closed { skip.insert(DefaultDeviceRegistry.probeSlot(base: base, index: index)) }
        }
        let frozenSkip = skip
        return { p in
            // A dongle whose USB strings cannot be read is never opened: librtlsdr resets one that
            // does not answer its first register write, and that is what this one is doing.
            if p.descriptorsUnreadable { return false }
            let base = DefaultDeviceRegistry.identityKey(serial: p.serial, manufacturer: p.manufacturer, product: p.product)
            return !frozenSkip.contains(DefaultDeviceRegistry.probeSlot(base: base, index: p.index))
        }
    }

    /// HackRF equivalent of `advanceTickAndProbeGate`. Device listing itself is non-invasive; the
    /// gate controls the brief open used to read the board id (needed to distinguish Pro from One).
    func hackrfProbeGate() -> @Sendable (HackRFProbe) -> Bool {
        var skip = Set<String>()
        for (id, entry) in entries {
            guard let serial = entry.hackrfSerial else { continue }
            let hackrf = entry.device as? HackRFDevice
            let closed: Bool
            if entry.descriptor.state == .notAnswering {
                closed = true
            } else if entry.descriptor.state == .inUse && !entry.heldExternally {
                closed = true
            } else if entry.heldExternally {
                closed = probeBackoff[id].map { pollTick < $0.retryAtTick } ?? false
            } else {
                closed = hackrf?.probe.probed ?? false
            }
            if closed { skip.insert(serial) }
        }
        let frozenSkip = skip
        return { !frozenSkip.contains($0.serial) }
    }

    /// Gate key for one physical dongle: identity base plus USB index (the index is what tells two
    /// serial-collision siblings apart within a pass).
    private static func probeSlot(base: String, index: UInt32) -> String { "\(base)@\(index)" }

    /// Records that one of our captures failed to claim the dongle because another program has it
    /// (`RTLSDRDevice.open` threw DEVICE_BUSY): the same outcome as a failed probe, so the dongle
    /// reads `IN_USE` with `held_externally` and is re-probed with backoff until it opens again.
    /// No-op for virtual devices and for dongles one of our captures already holds.
    package func markHeldExternally(id: DeviceID) {
        guard var entry = entries[id], entry.isPhysical,
              entry.descriptor.state != .disconnected, entry.descriptor.state != .notAnswering,
              !(entry.descriptor.state == .inUse && !entry.heldExternally) else { return }
        let first = !entry.heldExternally
        entry.heldExternally = true
        let delay = scheduleReprobe(id: id)
        (entry.device as? RTLSDRDevice)?.setState(.inUse)
        (entry.device as? HackRFDevice)?.setState(.inUse)
        var d = entry.descriptor
        d.state = .inUse
        d.features["held_externally"] = .flag(true)
        nameHolder(&d, was: entry.descriptor)
        let changed = d != entry.descriptor
        entry.descriptor = d
        entries[id] = entry
        if changed { publish(.changed(d)) }
        logProbeFailure(d, call: d.driver == HackRFDevice.driverName ? "hackrf_open_by_serial" : "rtlsdr_open",
                        rc: -3, first: first, nextMs: delay)
    }

    /// Schedules the next probe attempt for a dongle whose open just failed.
    private func scheduleReprobe(id: DeviceID) -> Int {
        let previous = probeBackoff[id]?.delayMs
        let delay = previous.map { min($0 * 2, DefaultDeviceRegistry.probeBackoffMaxMs) } ?? DefaultDeviceRegistry.probeBackoffMinMs
        let ticks = max(1, (delay + pollIntervalMs - 1) / pollIntervalMs)
        probeBackoff[id] = (pollTick + ticks, delay)
        return delay
    }

    /// Link-loss recovery for hosted `RTLTCPDevice`s: every `.disconnected` entry gets one `open()`
    /// attempt per poll (bounded by the device's connect timeout; `RTLTCPDevice.open` runs its
    /// blocking connect through `BlockingWork`, so the task itself never parks a pool thread). On
    /// success the entry is `.available` again and `arrived` is published under the same id so
    /// `SessionStore` rebinds detached captures through its normal path; a failure is retried on
    /// the next poll.
    private func reconnectDisconnectedRemotes() {
        for (id, entry) in entries where entry.isVirtual && entry.descriptor.state == .disconnected {
            guard let remote = entry.device as? RTLTCPDevice, !reconnecting.contains(id) else { continue }
            reconnecting.insert(id)
            Task { [weak self] in
                let ok: Bool
                do { try await remote.open(); ok = true } catch { ok = false }
                await self?.reconnectFinished(id: id, device: remote, ok: ok)
            }
        }
    }

    /// Actor-side tail of a reconnect attempt. Publishes `arrived` only when the device is still
    /// `.available` now: a link that died between `open()` returning and this hop leaves the entry
    /// `.disconnected` for the next poll instead of announcing a device that is already gone.
    /// Internal so tests can drive the race directly.
    func reconnectFinished(id: DeviceID, device: RTLTCPDevice, ok: Bool) {
        reconnecting.remove(id)
        guard ok, var entry = entries[id], entry.device === device, entry.descriptor.state == .disconnected else { return }
        let current = device.descriptor
        guard current.state == .available else { return }
        entry.descriptor = current
        entries[id] = entry
        publish(.arrived(entry.descriptor))
    }

    /// Whether a probe carries real tuner data (the open succeeded).
    static func isProbed(_ p: RTLSDRProbe) -> Bool { p.tuner != "unknown" }

    /// Strips the `#n` serial-collision suffix from an entry key.
    static func identityBase(of key: String) -> String {
        guard let hash = key.lastIndex(of: "#") else { return key }
        return String(key[..<hash])
    }

    /// Diffs one set of enumeration probes against the known dongles (split from `poll` so tests can
    /// drive it without hardware).
    func applyProbes(_ probes: [RTLSDRProbe]) {
        var seen: [String: Int] = [:]
        var present: [DeviceID: (RTLSDRProbe, String, Bool)] = [:]
        func key(_ p: RTLSDRProbe) -> (DeviceID, String, Bool) {
            let base = DefaultDeviceRegistry.identityKey(serial: p.serial, manufacturer: p.manufacturer, product: p.product)
            let n = seen[base, default: 0]
            seen[base] = n + 1
            let key = n == 0 ? base : "\(base)#\(n)"
            return (stableID(for: key), key, n > 0)
        }
        var unreadable: [RTLSDRProbe] = []
        for p in probes {
            if p.descriptorsUnreadable {
                unreadable.append(p)
                continue
            }
            let (id, k, collided) = key(p)
            present[id] = (p, k, collided)
        }
        // A dongle whose USB strings could not be read this pass has no identity of its own: it is
        // the known dongle the readable ones leave out, at the same index or the only one missing.
        // It stays listed rather than being announced as removed and as a new radio with no name.
        // One that matches nobody is listed under what it gave, and never opened (the gate).
        var unreadableKnown: [DeviceID: RTLSDRProbe] = [:]
        for p in unreadable {
            let missing = entries.filter { $0.value.rtlIndex != nil && present[$0.key] == nil && unreadableKnown[$0.key] == nil }
            if let id = missing.first(where: { $0.value.rtlIndex == p.index })?.key
                ?? (missing.count == 1 ? missing.first?.key : nil)
            {
                unreadableKnown[id] = p
            } else {
                let (id, k, collided) = key(p)
                present[id] = (p, k, collided)
            }
        }
        // Removed: known dongles not enumerated this pass.
        for (id, entry) in entries where entry.rtlIndex != nil && present[id] == nil && unreadableKnown[id] == nil {
            entries[id] = nil
            probeBackoff[id] = nil
            (entry.device as? RTLSDRDevice)?.setState(.disconnected)
            publish(.removed(id))
        }
        for (id, probe) in unreadableKnown {
            followIndex(id: id, probe.index)
            guard let entry = entries[id] else { continue }
            // A capture streaming from it is judged by its stream (the capture's stall check), not
            // by a descriptor read that the stream does not need.
            let ours = entry.descriptor.state == .inUse && !entry.heldExternally
            if !ours { noteFailure(id: id, reason: "its USB descriptors could not be read") }
        }
        // Arrived / changed.
        for (id, (probe, key, collided)) in present {
            if var entry = entries[id] {
                guard let rtl = entry.device as? RTLSDRDevice else { continue }
                if entry.descriptor.state == .notAnswering {
                    // Left alone until it re-enumerates: a pass without it removes the entry, and
                    // the next one with it is a new arrival with a clean count.
                    followIndex(id: id, probe.index)
                    continue
                }
                let ours = entry.descriptor.state == .inUse && !entry.heldExternally
                if probe.descriptorsUnreadable {
                    followIndex(id: id, probe.index)
                    if !ours { noteFailure(id: id, reason: "its USB descriptors could not be read") }
                    continue
                }
                if entry.awaitingRevive {
                    if probeBackoff[id].map({ pollTick >= $0.retryAtTick }) ?? true {
                        revive(id: id, entry: &entry, index: probe.index, collided: collided)
                    } else {
                        followIndex(id: id, probe.index)
                    }
                    continue
                }
                if !ours, let rc = probe.openError, !RTLSDRDevice.isClaimFailure(rc) {
                    // The open got past the claim and failed anyway: not another program, a dongle
                    // that is not answering. Counted, and retried on the backoff until the count
                    // says to stop.
                    followIndex(id: id, probe.index)
                    _ = scheduleReprobe(id: id)
                    noteFailure(id: id, reason: "rtlsdr_open rc \(rc)")
                    continue
                }
                if !ours, let rc = probe.openError {
                    // Still (or newly) claimed by another program.
                    let first = !entry.heldExternally
                    entry.heldExternally = true
                    let delay = scheduleReprobe(id: id)
                    rtl.setState(.inUse)
                    var d = rtl.descriptor
                    d.state = .inUse
                    d.features["serial_collision"] = .flag(collided)
                    d.features["held_externally"] = .flag(true)
                    nameHolder(&d, was: entry.descriptor)
                    if probe.index != entry.rtlIndex { rtl.setIndex(probe.index); entry.rtlIndex = probe.index }
                    let changed = d != entry.descriptor
                    entry.descriptor = d
                    entries[id] = entry
                    if changed { publish(.changed(d)) }
                    logProbeFailure(d, call: "rtlsdr_open", rc: rc, first: first, nextMs: delay)
                    continue
                }
                if !ours, DefaultDeviceRegistry.isProbed(probe) {
                    // An open that worked ends any run of failures, and its backoff.
                    entry.failures = 0
                    if !entry.heldExternally { probeBackoff[id] = nil }
                    entries[id] = entry
                }
                if entry.heldExternally, DefaultDeviceRegistry.isProbed(probe) {
                    // The other program let go: back to available with the real tuner/gain table.
                    entry.heldExternally = false
                    probeBackoff[id] = nil
                    rtl.setState(.available)
                    DefaultDeviceRegistry.logger.info("dongle \(entry.descriptor.serial) (\(entry.descriptor.model)) is available again")
                }
                if !ours, !DefaultDeviceRegistry.isProbed(rtl.probe), DefaultDeviceRegistry.isProbed(probe) {
                    rtl.updateProbe(probe)
                }
                var d = ours ? entry.descriptor : rtl.descriptor
                d.features["serial_collision"] = .flag(collided)
                if entry.heldExternally {
                    // Not probed this pass (inside its backoff): the holder last seen stands.
                    d.state = .inUse
                    d.features["held_externally"] = .flag(true)
                    Self.keepHolder(&d, from: entry.descriptor)
                } else {
                    d.features["held_externally"] = nil
                    Self.clearHolder(&d)
                }
                if ours {
                    // The descriptor is the capture's, so nothing is published, but the index still
                    // has to follow a re-enumeration: `poll` gates the probe open on it, and a stale
                    // one aims that open at the dongle we are streaming from.
                    followIndex(id: id, probe.index)
                    continue
                }
                if probe.index != entry.rtlIndex || d != entry.descriptor {
                    rtl.setIndex(probe.index)
                    entry.rtlIndex = probe.index
                    entry.descriptor = d
                    entries[id] = entry
                    publish(.changed(d))
                }
            } else {
                let device = RTLSDRDevice(probe: probe, id: id)
                device.setOnStateChange { [weak self] state in
                    guard let self else { return }
                    // Fired from the USB thread when rtlsdr_read_async dies; hop to the actor to publish.
                    Task { await self.deviceStateChanged(id: id, state: state) }
                }
                var d = device.descriptor
                d.features["serial_collision"] = .flag(collided)
                var entry = Entry(descriptor: d, device: device, rtlIndex: probe.index, key: key)
                let claimed = probe.openError.map(RTLSDRDevice.isClaimFailure) ?? false
                if claimed, let rc = probe.openError {
                    entry.heldExternally = true
                    let delay = scheduleReprobe(id: id)
                    device.setState(.inUse)
                    d.state = .inUse
                    d.features["held_externally"] = .flag(true)
                    nameHolder(&d, was: nil)
                    entry.descriptor = d
                    logProbeFailure(d, call: "rtlsdr_open", rc: rc, first: true, nextMs: delay)
                }
                entries[id] = entry
                publish(.arrived(d))
                if probe.descriptorsUnreadable {
                    noteFailure(id: id, reason: "its USB descriptors could not be read")
                } else if !claimed, let rc = probe.openError {
                    _ = scheduleReprobe(id: id)
                    noteFailure(id: id, reason: "rtlsdr_open rc \(rc)")
                }
            }
        }
    }

    /// Points a listed dongle's entry and device at the index this pass found it at.
    private func followIndex(id: DeviceID, _ index: UInt32) {
        guard var entry = entries[id], entry.rtlIndex != index else { return }
        (entry.device as? RTLSDRDevice)?.setIndex(index)
        entry.rtlIndex = index
        entries[id] = entry
    }

    /// Diffs HackRF discovery against the physical HackRF entries. A successful first probe names
    /// the board (including HackRF Pro); skipped probes preserve that cached capability descriptor.
    func applyHackRFProbes(_ probes: [HackRFProbe]) {
        var seen: [String: Int] = [:]
        var present: [DeviceID: (HackRFProbe, String, Bool)] = [:]
        for probe in probes {
            let base = DefaultDeviceRegistry.hackrfIdentityKey(serial: probe.serial)
            let n = seen[base, default: 0]
            seen[base] = n + 1
            let key = n == 0 ? base : "\(base)#\(n)"
            present[stableID(for: key)] = (probe, key, n > 0)
        }

        for (id, entry) in entries where entry.hackrfSerial != nil && present[id] == nil {
            entries[id] = nil
            probeBackoff[id] = nil
            (entry.device as? HackRFDevice)?.setState(.disconnected)
            publish(.removed(id))
        }

        for (id, (probe, key, collided)) in present {
            if var entry = entries[id] {
                guard let hackrf = entry.device as? HackRFDevice else { continue }
                // Left alone until it re-enumerates (`noteFailure`).
                if entry.descriptor.state == .notAnswering { continue }
                let ours = entry.descriptor.state == .inUse && !entry.heldExternally
                if !ours, let rc = probe.openError {
                    let first = !entry.heldExternally
                    entry.heldExternally = true
                    let delay = scheduleReprobe(id: id)
                    hackrf.setState(.inUse)
                    var descriptor = hackrf.descriptor
                    descriptor.state = .inUse
                    descriptor.features["serial_collision"] = .flag(collided)
                    descriptor.features["held_externally"] = .flag(true)
                    nameHolder(&descriptor, was: entry.descriptor)
                    let changed = descriptor != entry.descriptor
                    entry.descriptor = descriptor
                    entries[id] = entry
                    if changed { publish(.changed(descriptor)) }
                    logProbeFailure(descriptor, call: probe.openErrorCall, rc: rc,
                                    first: first, nextMs: delay)
                    continue
                }
                if entry.heldExternally, probe.probed {
                    entry.heldExternally = false
                    probeBackoff[id] = nil
                    hackrf.setState(.available)
                    DefaultDeviceRegistry.logger.info("HackRF \(entry.descriptor.serial) (\(entry.descriptor.model)) is available again")
                }
                if !ours, !hackrf.probe.probed, probe.probed { hackrf.updateProbe(probe) }
                guard !ours else { continue }
                var descriptor = hackrf.descriptor
                descriptor.features["serial_collision"] = .flag(collided)
                if entry.heldExternally {
                    // Not probed this pass (inside its backoff): the holder last seen stands.
                    descriptor.state = .inUse
                    descriptor.features["held_externally"] = .flag(true)
                    Self.keepHolder(&descriptor, from: entry.descriptor)
                } else {
                    descriptor.features["held_externally"] = nil
                    Self.clearHolder(&descriptor)
                }
                if descriptor != entry.descriptor {
                    entry.descriptor = descriptor
                    entries[id] = entry
                    publish(.changed(descriptor))
                }
            } else {
                let device = HackRFDevice(probe: probe, id: id)
                device.setOnStateChange { [weak self] state in
                    guard let self else { return }
                    Task { await self.deviceStateChanged(id: id, state: state) }
                }
                var descriptor = device.descriptor
                descriptor.features["serial_collision"] = .flag(collided)
                var entry = Entry(descriptor: descriptor, device: device, rtlIndex: nil,
                                  hackrfSerial: probe.serial, key: key)
                if let rc = probe.openError {
                    entry.heldExternally = true
                    let delay = scheduleReprobe(id: id)
                    device.setState(.inUse)
                    descriptor.state = .inUse
                    descriptor.features["held_externally"] = .flag(true)
                    nameHolder(&descriptor, was: nil)
                    entry.descriptor = descriptor
                    logProbeFailure(descriptor, call: probe.openErrorCall, rc: rc,
                                    first: true, nextMs: delay)
                }
                entries[id] = entry
                publish(.arrived(descriptor))
            }
        }
    }

    private func logProbeFailure(_ d: DeviceDescriptor, call: String, rc: Int32, first: Bool, nextMs: Int) {
        let holder = USBHolder(features: d.features)
        let who: String
        if let holder, holder.pid == getpid() {
            who = "this daemon's own stale handle"
        } else if let holder {
            who = "\(holder.name) (pid \(holder.pid))"
        } else {
            who = "another program"
        }
        if first {
            DefaultDeviceRegistry.logger.info("radio \(d.serial) (\(d.model)) could not be opened (\(call) rc \(rc)): \(who) holds it; reported IN_USE, re-checking in \(nextMs / 1000) s (backoff up to \(DefaultDeviceRegistry.probeBackoffMaxMs / 1000) s)")
        } else {
            DefaultDeviceRegistry.logger.debug("radio \(d.serial) still held by \(who) (\(call) rc \(rc)); next check in \(nextMs / 1000) s")
        }
    }

    // MARK: Who holds a radio

    /// Names who holds a radio another process has, in `held_by` and `held_by_pid`, asked afresh on
    /// every failed open because the holder can change; both go when nobody is named. The
    /// daemon's own pid is a stale handle (a failed claim libusb never let go of): the radio stays
    /// IN_USE, since nothing can open it, and the log says so once, when it is first seen.
    private func nameHolder(_ d: inout DeviceDescriptor, was previous: DeviceDescriptor?) {
        let holder = holderLookup(d.serial, d.driver)
        d.features[USBHolder.nameFeature] = holder.map { .text($0.name) }
        d.features[USBHolder.pidFeature] = holder.map { .integer(Int64($0.pid)) }
        let own = getpid()
        if holder?.pid == own, previous.flatMap({ USBHolder(features: $0.features) })?.pid != own {
            DefaultDeviceRegistry.logger.warning(
                "radio \(d.serial) (\(d.model)): the daemon itself (pid \(own)) holds a stale handle on it, so nothing can open it; restarting the daemon or replugging the radio clears it")
        }
    }

    /// Carries the holder named on the last failed open into a descriptor rebuilt without a probe.
    private static func keepHolder(_ d: inout DeviceDescriptor, from previous: DeviceDescriptor) {
        d.features[USBHolder.nameFeature] = previous.features[USBHolder.nameFeature]
        d.features[USBHolder.pidFeature] = previous.features[USBHolder.pidFeature]
    }

    private static func clearHolder(_ d: inout DeviceDescriptor) {
        d.features[USBHolder.nameFeature] = nil
        d.features[USBHolder.pidFeature] = nil
    }
}
