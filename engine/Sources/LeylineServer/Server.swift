// SPDX-License-Identifier: GPL-3.0-or-later

// Daemon assembly and lifecycle (docs/dev/engine-internals.md "Daemon lifecycle").

import EngineCore
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import LeylineProto
import Logging
import Synchronization

/// Everything a running daemon owns: device registry, session store, bulk registry and the gRPC
/// server on a UDS. `run()` serves until `shutdown()`; tests drive the same object in-process.
package final class Daemon: Sendable {
    package struct Config {
        var socketPath: String
        var pidfile: String?
        var pollMs: Int
        /// false hides the machine's USB dongles from this daemon: it hosts only what is attached
        /// to it (file devices, rtl_tcp). For a daemon that must be hermetic, such as an eval's.
        var enumerateHardware: Bool
        /// Presence grace before non-persistent channels of absent clients are reaped.
        var presenceGraceNs: UInt64
        var registryPersistPath: String?
        /// Remote dongles (rtl_tcp servers) to attach at startup. Failures are logged, never fatal.
        var rtltcp: [RTLTCPEndpoint]
        /// The remembered attach list; nil puts `devices.json` beside the socket.
        var devicesPath: String?
        /// Where to look for decoder plugins, in order: the `--decoders` flags and
        /// `LEYLINE_DECODERS`, then the platform default (docs/design/decoders.md, "Decisions":
        /// "Manifest: a file, not a flag"). A test names one directory of its own.
        var decoderSearchPath: [String]
        /// Where kept records live, and the retention applied to them.
        var storePath: String
        var storeCapBytes: UInt64
        var storeAgeDays: UInt32
        /// Where recordings live, and the retention applied to them. The cap is a fixed number in
        /// one flag rather than a fraction of free space: predictable, and the same shape as the
        /// kept-records store (docs/design/recording.md, "Retention").
        var recordingsPath: String
        var recordingsCapBytes: UInt64
        var recordingsAgeDays: UInt32
        /// The data directory: `ai.json`, and `secrets/credentials.json` where there is no keychain
        /// (docs/dev/engine-internals.md, "Credentials and usage").
        var dataPath: String
        /// Where provider keys are kept; nil is the platform's (`defaultSecretStore`), the login
        /// keychain on macOS. A test passes a file store in its own directory so it never writes
        /// to the Mac's keychain; `DaemonTestHarness` stops a test daemon that would reach the
        /// keychain or the default data directory, store or recordings.
        var secretStore: (any SecretStore)?
        /// `--secrets`: which store `defaultSecretStore` makes when `secretStore` is nil; nil reads
        /// `LEYLINE_SECRETS`, then takes the platform's.
        package var secrets: SecretsKind?
        /// The `ley` the daemon runs for its workers (`--ley`, `LEYLINE_LEY`); nil finds one with
        /// `programLocator`: beside `leylined`, then `PATH`.
        var leyPath: String?
        var programLocator: ProgramLocator = .init()
        /// When an idle conversation ends; a test shortens it and brings its own clock.
        var conversationTiming = ConversationStore.Timing()
        /// The automations' clock and tick; a test brings its own clock, or ticks by hand.
        var automationTiming = AutomationStore.Timing()
        /// The radio side's clock and how often a held monitor tries for the radio again.
        var automationRadioTiming = AutomationRuntime.Timing()
        /// `--file-scan-dwell`: the shortest dwell a scan on a file device runs at, in ms; 0 leaves
        /// the request's. A check scene sets it to see a sweep in progress; other radios ignore it.
        package var fileScanDwellMs: UInt32 = 0
        /// `--hide-test-decoders`: ListDecoders leaves the `test_only` manifests out even under
        /// `--no-hardware`, which lists them otherwise (`listsTestOnly`). A site scene's daemon sets
        /// it, so its pictures show the decoders a person's app lists.
        package var hideTestDecoders = false
        /// `--test-held-radio`: radios hosted at start that read as held by another program or by
        /// the daemon itself and refuse every open (`HeldTestDevice`), for check scenes. Only a
        /// daemon that does not enumerate hardware hosts them.
        package var heldTestRadios: [HeldTestDevice.Spec] = []

        /// Whether ListDecoders includes the `test_only` manifests: under `--no-hardware`, unless
        /// `--hide-test-decoders`.
        var listsTestOnly: Bool { !enumerateHardware && !hideTestDecoders }
        /// How long a live decode job's capture may deliver nothing before the job goes DEGRADED
        /// (`StreamStall`); a test shortens it.
        var decodeStallAfter: Duration = StreamStall.defaultAfter
        /// How long a capture may deliver nothing before it goes CAPTURE_STALLED, and how long a
        /// stalled one waits for its one reopen (`SessionStore+Stalls.swift`); a test shortens both.
        var captureStallAfter: Duration = StreamStall.defaultAfter
        var captureReopenAfter: Duration = CaptureStall.defaultReopenAfter
        /// Reported in `DaemonInfo` and the startup log line: the executable passes its generated
        /// `leylinedVersion`, a test its own string.
        var version: String

        package init(socketPath: String, pidfile: String? = nil, pollMs: Int = 1000, enumerateHardware: Bool = true,
                     presenceGraceNs: UInt64 = 5_000_000_000, registryPersistPath: String? = nil,
                     rtltcp: [RTLTCPEndpoint] = [], devicesPath: String? = nil,
                     decoderSearchPath: [String] = [defaultDecodersPath()], storePath: String = defaultStorePath(),
                     storeCapBytes: UInt64 = 2 << 30, storeAgeDays: UInt32 = 90,
                     recordingsPath: String = defaultRecordingsPath(), recordingsCapBytes: UInt64 = 20 << 30,
                     recordingsAgeDays: UInt32 = 0, dataPath: String = defaultDataDirectory(),
                     leyPath: String? = nil, version: String)
        {
            self.socketPath = socketPath
            self.pidfile = pidfile
            self.pollMs = pollMs
            self.enumerateHardware = enumerateHardware
            self.presenceGraceNs = presenceGraceNs
            self.registryPersistPath = registryPersistPath
            self.rtltcp = rtltcp
            self.devicesPath = devicesPath
            self.decoderSearchPath = decoderSearchPath
            self.storePath = storePath
            self.storeCapBytes = storeCapBytes
            self.storeAgeDays = storeAgeDays
            self.recordingsPath = recordingsPath
            self.recordingsCapBytes = recordingsCapBytes
            self.recordingsAgeDays = recordingsAgeDays
            self.dataPath = dataPath
            self.leyPath = leyPath
            self.version = version
        }
    }

    /// A parsed `--rtltcp host:port`.
    package struct RTLTCPEndpoint: Equatable, Sendable {
        var host: String
        var port: UInt16
    }

    /// Parses `host:port` / `[v6::addr]:port` strings. Throws INVALID_ARGUMENT on a malformed entry.
    package static func parseRTLTCPEndpoints(_ specs: [String]) throws -> [RTLTCPEndpoint] {
        try specs.map { spec in
            guard let colon = spec.lastIndex(of: ":"), colon != spec.startIndex,
                  let port = UInt16(spec[spec.index(after: colon)...]), port > 0 else {
                throw EngineError.invalidArgument("--rtltcp expects host:port, got \"\(spec)\"", target: spec)
            }
            var host = String(spec[..<colon])
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            guard !host.isEmpty else { throw EngineError.invalidArgument("--rtltcp expects host:port, got \"\(spec)\"", target: spec) }
            return RTLTCPEndpoint(host: host, port: port)
        }
    }

    let config: Config
    let registry: DefaultDeviceRegistry
    let store: SessionStore
    /// rtl_tcp endpoints the daemon keeps across restarts.
    let remembered: RememberedDevices
    let streams: StreamRegistry
    let jobs: JobStore
    /// The user's provider keys and each feature's model.
    let credentials: CredentialStore
    /// What every provider call used, as its worker or plugin reported it.
    let ledger: Ledger
    /// The assistant's conversations and their workers.
    let conversations: ConversationStore
    /// The automations, which wake those conversations.
    let automations: AutomationStore
    let runtime: AutomationRuntime
    private let server: GRPCServer<HTTP2ServerTransport.Posix>
    private let log = Logger(label: "leyline.daemon")
    /// `secretStoreLocation` of the key store, logged at start-up.
    private let secretsLocation: String
    private let teardown = TeardownGate()
    /// The one-daemon-per-socket lock, held from the top of `run()` until it returns.
    private let lock = Mutex<DaemonLock?>(nil)

    package init(config: Config) {
        self.config = config
        registry = DefaultDeviceRegistry(persistPath: config.registryPersistPath, pollIntervalMs: config.pollMs,
                                         enumerateHardware: config.enumerateHardware)
        let info = DaemonInfo(version: config.version, pid: Int64(getpid()), startedAtNs: WallClock.realNowNs(), socketPath: config.socketPath,
                              recordingsCapBytes: config.recordingsCapBytes)
        remembered = RememberedDevices(path: config.devicesPath ?? RememberedDevices.pathBeside(socket: config.socketPath))
        store = SessionStore(registry: registry, info: info, presenceGraceNs: config.presenceGraceNs, remembered: remembered)
        streams = StreamRegistry(store: store)
        let allocator = SessionCaptureAllocator(store: store)
        let decoders = DecoderRegistry(searchPath: config.decoderSearchPath)
        let recordStore = RecordStore(directory: config.storePath, capBytes: config.storeCapBytes, ageDays: config.storeAgeDays)
        let recordings = RecordingStore(directory: config.recordingsPath, capBytes: config.recordingsCapBytes,
                                        ageDays: config.recordingsAgeDays)
        let secrets = config.secretStore
            ?? defaultSecretStore(dataPath: config.dataPath, kind: config.secrets ?? SecretsKind.fromEnvironment())
        secretsLocation = secretStoreLocation(secrets)
        credentials = CredentialStore(path: CredentialStore.path(inData: config.dataPath), secrets: secrets)
        ledger = Ledger(path: Ledger.path(inStore: config.storePath))
        let usage = UsageRecorder(ledger: ledger, credentials: credentials, store: store)
        jobs = JobStore(store: store, allocator: allocator, decoders: decoders, records: recordStore,
                        recordings: recordings, usage: usage, credentials: credentials,
                        fileScanDwellMs: config.fileScanDwellMs, decodeStallAfter: config.decodeStallAfter)
        let notes = NoteStore(directory: NoteStore.directory(inData: config.dataPath))
        let worker = WorkerProcess(leyPath: config.leyPath, locator: config.programLocator, socketPath: config.socketPath)
        let session = store
        // The conversation store tells the automation store what its conversations do, and the
        // automation store wakes them: each needs the other, so the hearing goes through a box
        // filled once both exist.
        let hearing = ConversationHearing()
        conversations = ConversationStore(credentials: credentials, spawner: worker,
                                          directory: ConversationStore.directory(inData: config.dataPath),
                                          timing: config.conversationTiming,
                                          forget: {
                                              await session.forgetConversation($0)
                                              hearing.deleted($0)
                                          }) {
            await session.publishConversation($0, by: $1)
            hearing.changed($0)
        }
        let conversationStore = conversations
        automations = AutomationStore(path: AutomationStore.path(inStore: config.storePath), timing: config.automationTiming,
                                      wake: { await conversationStore.wake($0) },
                                      lookup: { try? await conversationStore.get($0).state }) {
            await session.publishAutomation($0, version: $1, by: $2)
        }
        hearing.fill(automations)
        // The radio side of the automations: what watches a carrier, a record or a job, and what
        // listens, records, notes and notifies.
        runtime = AutomationRuntime(jobs: jobs, session: store, notes: notes, timing: config.automationRadioTiming) {
            try? await conversationStore.get($0).startedBy
        }
        // Transport policy for a local, user-trusted socket. The default keepalive policy counts any
        // client PING arriving sooner than five minutes after the previous one as a strike while a
        // stream is open and sends GOAWAY on the third strike — but grpc-go pings for bandwidth
        // estimation whenever data flows, so a busy bulk stream got its connection dropped after
        // about a second. Pings are harmless here; allow them at any rate.
        var transport = HTTP2ServerTransport.Posix.Config.defaults
        transport.connection.keepalive.clientBehavior = .init(minPingIntervalWithoutCalls: .zero, allowWithoutCalls: true)
        server = GRPCServer(
            transport: .http2NIOPosix(address: .unixDomainSocket(path: config.socketPath), transportSecurity: .plaintext, config: transport),
            services: [
                ControlService(store: store, recordings: recordings, jobs: jobs),
                TelemetryService(store: store, jobs: jobs),
                BulkService(store: store, registry: streams),
                JobsService(jobs: jobs, store: store),
                DecodersService(jobs: jobs, store: store, listsTestOnly: config.listsTestOnly),
                ResourcesService(jobs: jobs, notes: notes, store: store),
                NotesService(notes: notes, store: store),
                CredentialsService(credentials: credentials, worker: worker, store: store, jobs: jobs),
                UsageService(recorder: usage, store: store),
                AssistantService(conversations: conversations, store: store),
                AutomationsService(automations: automations, store: store),
            ],
            interceptors: [ClientContextInterceptor()]
        )
    }

    /// Removes a stale socket file (nothing listening) or throws if a live daemon owns it.
    static func prepareSocket(path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            return
        }
        if socketIsLive(path: path) {
            throw EngineError(code: EngineError.Code.socketInUse, message: "another leylined is listening on \(path)", target: path)
        }
        try FileManager.default.removeItem(atPath: path)
    }

    /// True when a connect() to the UDS succeeds.
    static func socketIsLive(path: String) -> Bool {
        // Glibc imports SOCK_STREAM as the `__socket_type` enum; Darwin as a plain Int32.
        #if os(Linux)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        let sockType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, sockType, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let ok = withUnsafeMutablePointer(to: &addr.sun_path) { ptr -> Bool in
            let cap = MemoryLayout.size(ofValue: ptr.pointee)
            guard path.utf8.count < cap else { return false }
            ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                _ = path.withCString { strcpy(dst, $0) }
            }
            return true
        }
        guard ok else { return false }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) == 0 }
        }
    }

    /// Takes the socket's lock, prepares the socket, writes the pidfile, starts device polling and
    /// the store mirror, then serves until `shutdown()`. Cleans up the socket and pidfile on the
    /// way out, then lets the lock go.
    package func run() async throws {
        // Before the liveness probe, the unlink, the bind and the first look at the radios: two
        // daemons started together both pass the probe, and both opening one radio is what left a
        // stale claim on it that only a restart cleared.
        let held = try DaemonLock.acquire(socket: config.socketPath, pidfile: config.pidfile)
        lock.withLock { $0 = held }
        defer { lock.withLock { $0?.release(); $0 = nil } }
        try Self.prepareSocket(path: config.socketPath)
        if let pid = config.pidfile {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: pid).deletingLastPathComponent(), withIntermediateDirectories: true)
            try "\(getpid())\n".write(toFile: pid, atomically: true, encoding: .utf8)
        }
        await registry.start()
        // Retention at start, as the design doc says: a store over its cap or its age is trimmed
        // before anything new is written to it.
        await jobs.records.retain()
        // A recording the last daemon was still writing is closed rather than resumed: the part's
        // WAV header is repaired from the file's length and the manifest records `restart`. A
        // restart ends a recording (docs/design/recording.md, "Retune, detach and restart").
        await jobs.repairRecordings()
        await attachRemoteDongles()
        await attachHeldTestRadios()
        await store.startDeviceMirror()
        await store.startStallWatch(after: config.captureStallAfter, reopenAfter: config.captureReopenAfter)
        await streams.install()
        // Kept decode jobs the last daemon was running come back once a radio is here.
        await jobs.resumeKept()
        let table = jobs
        await store.setJobsProvider { await table.snapshot() }
        await store.setClientGoneHook { await table.clientGone($0) }
        let keys = credentials
        await store.setAIProvider { await keys.snapshot() }
        // The ledger is folded and trimmed to its retention before the first report is added.
        let ledger = ledger
        await ledger.load()
        await store.setUsageProvider { await ledger.lines() }
        // Kept conversations come back without a worker; the first message to one starts it.
        let conversations = conversations
        await conversations.load()
        await store.setConversationsProvider { await conversations.list() }
        // After the conversations, so a wake that waited across the restart finds its own.
        let automations = automations
        await automations.load()
        await runtime.attach(automations)
        await automations.attach(runtime: runtime)
        await store.setAutomationsProvider { await automations.list() }
        await automations.start()
        log.info("AI keys in \(secretsLocation)")
        log.info("leylined \(config.version) listening on \(config.socketPath)")
        var served: (any Error)?
        do { try await server.serve() } catch { served = error }
        // The listener stops at the top of `shutdown()`, long before the captures and devices go,
        // so the socket and pidfile wait for teardown to finish: while those paths exist a second
        // daemon treats this one as live instead of racing it for the radios.
        await teardown.wait()
        try? FileManager.default.removeItem(atPath: config.socketPath)
        if let pid = config.pidfile { try? FileManager.default.removeItem(atPath: pid) }
        if let served { throw served }
    }

    /// Opens and attaches every rtl_tcp source the daemon starts with: the `--rtltcp` flags first,
    /// then the endpoints remembered from earlier attaches, deduplicated on `host:port` so an
    /// endpoint named both ways is opened once and belongs to the flag, so it counts as the
    /// operator's configuration rather than a client's. A server that cannot be reached is hosted
    /// anyway, as a `DISCONNECTED` device the registry's reconnect poll keeps calling: one dead
    /// remote never keeps the daemon from serving local dongles, and a remote that is powered off
    /// attaches as soon as it responds.
    func attachRemoteDongles() async {
        var seen: Set<String> = []
        let flagged = config.rtltcp.map { (endpoint: $0, origin: VirtualDeviceOrigin.operatorFlag) }
        let saved = await remembered.list().map {
            (endpoint: RTLTCPEndpoint(host: $0.host, port: $0.port), origin: VirtualDeviceOrigin.client)
        }
        for (ep, origin) in (flagged + saved).filter({ seen.insert("\($0.endpoint.host):\($0.endpoint.port)").inserted }) {
            let device = RTLTCPDevice(host: ep.host, port: ep.port)
            var reached = true
            do {
                try await device.open()
            } catch {
                reached = false
                // The reconnect poll only retries devices the registry holds, so hosting this one
                // disconnected lets it reconnect.
                device.setState(.disconnected)
                log.warning("rtl_tcp \(ep.host):\(ep.port) is not answering (\(error)); hosting it and waiting")
            }
            do {
                let attachment = try await registry.attachVirtualDevice(device, origin: origin)
                let id = attachment.descriptor.id.string
                if attachment.alreadyHosted {
                    log.info("rtl_tcp \(ep.host):\(ep.port) already attached as \(id)")
                } else if reached {
                    log.info("attached rtl_tcp \(ep.host):\(ep.port) as \(id) (\(device.tunerName))")
                } else {
                    log.info("attached rtl_tcp \(ep.host):\(ep.port) as \(id), disconnected")
                }
            } catch {
                log.error("rtl_tcp \(ep.host):\(ep.port): \(error)")
                await device.close()
            }
        }
    }

    /// Hosts each `--test-held-radio`, in the order given, under `--no-hardware` only: a daemon
    /// with the machine's radios never lists a made-up one beside them.
    func attachHeldTestRadios() async {
        guard !config.heldTestRadios.isEmpty else { return }
        guard !config.enumerateHardware else {
            log.warning("--test-held-radio is for a daemon with --no-hardware; no test radio hosted")
            return
        }
        for (i, spec) in config.heldTestRadios.enumerated() {
            let device = HeldTestDevice(spec: spec, index: i + 1)
            do {
                let id = try await registry.attachVirtualDevice(device, origin: .operatorFlag).descriptor.id.string
                log.notice("test radio \(spec.model) hosted as \(id), held (\(spec.holder)); it never opens")
            } catch {
                log.error("test radio \(spec.model): \(error)")
            }
        }
    }

    /// Waits until the listener is accepting connections (for in-process tests).
    func waitUntilListening(timeoutNs: UInt64 = 5_000_000_000) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNs
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if (try? await server.listeningAddress) != nil { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// Graceful stop: the listener stops accepting first, then streams close, captures stop and
    /// devices close.
    package func shutdown() async {
        log.info("shutting down")
        teardown.arm()
        defer { teardown.open() }
        // First of all: teardown takes seconds (a running sweep can hold a capture for ~3 s), and an
        // RPC accepted during that window would build state after the store that owns it is gone.
        server.beginGracefulShutdown()
        // Every assistant worker goes and every conversation watch ends; the conversations stay
        // on disk for the next daemon.
        await automations.stop()
        await conversations.stopAll()
        // Before the store: a running sweep holds a lease on a capture and must give it back
        // while there is still a store to give it back to.
        await jobs.cancelAll()
        await streams.closeAll()
        await store.shutdown()
        await registry.stop()
    }
}

/// What the conversation store's events say to the automation store, which is made after it: a
/// conversation that changed (an idle one is offered the wakes that wait for it, an ended one
/// cancels its automations) and one that was deleted. Each is heard on a task of its own, so the
/// conversation store never waits on a wake it caused.
final class ConversationHearing: Sendable {
    private let automations = Mutex<AutomationStore?>(nil)

    func fill(_ store: AutomationStore) {
        automations.withLock { $0 = store }
    }

    func changed(_ conversation: Leyline_V1_Conversation) {
        guard let store = automations.withLock({ $0 }) else { return }
        let id = conversation.conversationID
        let state = conversation.state
        Task { await store.conversationChanged(id, state: state) }
    }

    func deleted(_ id: String) {
        guard let store = automations.withLock({ $0 }) else { return }
        Task { await store.conversationDeleted(id) }
    }
}

/// A one-shot gate with a single waiter, used to hold the daemon's socket and pidfile until
/// teardown has finished. `arm()` closes it, `open()` releases the waiter, and a wait on a gate
/// that was never armed returns at once. Waiting ends on cancellation, like any stream read.
final class TeardownGate: Sendable {
    private let armed = Mutex(false)
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func arm() {
        armed.withLock { $0 = true }
    }

    func open() {
        continuation.finish()
    }

    func wait() async {
        guard armed.withLock({ $0 }) else { return }
        for await _ in stream {}
    }
}
