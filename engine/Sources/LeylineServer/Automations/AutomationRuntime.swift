// SPDX-License-Identifier: GPL-3.0-or-later

// The radio side of the automations (docs/plans/automation.md, AU-3; docs/dev/engine-internals.md,
// "Automations"): what watches a radio `when` and carries out the actions that act on the radio.
//
// `AutomationStore` keeps the automations, counts their firings and wakes their conversations; this
// actor does what needs the radio. It arms an active automation whose `when` is on the radio:
//
// - a carrier `when` holds a monitor on its range (`JobStore.startHeldMonitor`, which yields to a
//   person's tune) and folds its detections (`CarrierFold`); each up or down edge the trigger asks
//   for is a firing it hands the store;
// - a record `when` reads `RecordHub` and fires on each record its predicate matches;
// - a job `when` reads the event plane and fires once for each job and state it names.
//
// The store hands each firing back here for the actions (`act`): listen, record, note and notify.
// Everything the runtime starts acts as the automation (`identity`, a job's kind under the
// automation's id), so it is never a person at the controls, and it goes when the automation ends.

import EngineCore
import Foundation
import LeylineProto
import Logging

/// One firing of a radio `when`, as the runtime hands it to the store.
struct RadioFiring: Sendable {
    var event: Leyline_V1_AutomationEvent
    /// Whether it counts toward max_firings: a BOTH trigger's down edge does not.
    var counts = true
    /// The fold's carrier, for a carrier `when`.
    var carrier: CarrierFold.Carrier?
    var edge: CarrierFold.Edge?
    var record: Leyline_V1_DecodeRecord?
    var job: Leyline_V1_Job?
}

/// What the actions of one firing did, in words, with the first error.
struct ActionsDone: Sendable {
    var summaries: [String] = []
    var error: EngineError?
}

actor AutomationRuntime {
    /// The most recordings one automation runs at once.
    static let maxRecordings = 3
    static let defaultRecordHangMs: UInt32 = 500
    static let maxTemplateCharacters = 1000
    /// How often a carrier fold looks for carriers that have gone down.
    static let expireEvery: Duration = .milliseconds(250)
    /// The tolerance a carrier is "on" a plan channel within, the band plan's (bands.go).
    static let channelToleranceHz: UInt64 = 6_000

    struct Timing: Sendable {
        var now: @Sendable () -> Int64 = { WallClock.nowNs() }
        /// How often a held monitor that waits for the radio tries again.
        var retryAfter: Duration = JobStore.heldMonitorRetry
        var timeZone: TimeZone = .current
    }

    /// The conversation's starter, for listen's owner; nil for a conversation the daemon does not keep.
    typealias Starter = @Sendable (String) async -> Leyline_V1_ClientInfo?

    private struct Listening {
        var channelID: ChannelID
        var carrierID: Int
        var hz: UInt64
        var peakSNRDB: Double
    }

    private struct Armed {
        var automation: Leyline_V1_Automation
        var tasks: [Task<Void, Never>] = []
        var monitor: JobID?
        var fold: CarrierFold?
        var radio = Leyline_V1_AutomationRadio()
        var listening: Listening?
        /// The channel listen keeps of its own when the owner has none on the capture.
        var ownChannel: ChannelID?
        /// carrier id -> the record job recording it.
        var records: [Int: JobID] = [:]
        /// For a job `when`: each job and state already fired for.
        var seen: Set<String> = []
    }

    private let jobs: JobStore
    private let session: SessionStore
    private let notes: NoteStore
    private let starter: Starter
    private let timing: Timing
    private let notifier = Notifier()
    private weak var store: AutomationStore?
    private var armed: [String: Armed] = [:]
    private let log = Logger(label: "leyline.automations.radio")

    init(jobs: JobStore, session: SessionStore, notes: NoteStore, timing: Timing = Timing(), starter: @escaping Starter) {
        self.jobs = jobs
        self.session = session
        self.notes = notes
        self.timing = timing
        self.starter = starter
    }

    func attach(_ store: AutomationStore) {
        self.store = store
    }

    /// Who the automation acts as: a job's kind, so nothing it does is a person at the controls,
    /// under its own id, so the claims and the jobs it starts name it.
    static func identity(_ automation: Leyline_V1_Automation) -> ClientContext {
        ClientContext(id: automation.automationID, kind: "job", label: "\"\(automation.name)\"")
    }

    // MARK: Checks at create

    /// The refusals that need the daemon's radios: a carrier range wider than any radio here
    /// could watch in one capture. With no radio here nothing is refused; the automation waits.
    func check(_ when: Leyline_V1_AutomationTrigger) async throws {
        guard case .carrier(let carrier)? = when.kind else { return }
        let range = carrier.range.minHz ... carrier.range.maxHz
        let state = await session.snapshot(scope: .daemon)
        var rates: [UInt64] = []
        for device in state.devices where carrier.deviceID.isEmpty || device.deviceID == carrier.deviceID {
            if let cap = state.captures.first(where: { $0.deviceID == device.deviceID }), cap.sampleRate > 0 {
                rates.append(cap.sampleRate)
            }
            // A held monitor opens a radio at its fastest rate, as a sweep does (`bestRate`).
            rates += device.sampleRates
        }
        guard let widest = rates.max() else { return }
        // A monitor puts the band 10% of the span above the centre and analyses to 45%.
        let usable = UInt64((SweepPlan.edgeFraction - 0.10) * Double(widest))
        guard range.upperBound - range.lowerBound <= usable else {
            throw EngineError.invalidArgument(JobStore.tooWide(range, sampleRate: widest), target: "when")
        }
    }

    // MARK: Arming

    /// Starts watching the automation's `when`. An automation armed already is left as it is.
    func arm(_ automation: Leyline_V1_Automation) async {
        let id = automation.automationID
        guard armed[id] == nil else { return }
        var entry = Armed(automation: automation)
        switch automation.when.kind {
        case .carrier(let trigger)?:
            let rules = CarrierFold.Rules(trigger)
            entry.fold = CarrierFold(rules: rules)
            entry.radio.state = .waiting
            entry.radio.detail = "starting"
            entry.radio.sinceNs = timing.now()
            armed[id] = entry
            let range = trigger.range.minHz ... trigger.range.maxHz
            let monitor = await jobs.startHeldMonitor(range: range, deviceID: trigger.deviceID, owner: Self.identity(automation),
                                                      retryAfter: timing.retryAfter,
                                                      forgetAfterMs: rules.hangNs / 1_000_000) { [weak self] event in
                await self?.heard(id, event)
            }
            armed[id]?.monitor = monitor
            armed[id]?.radio.monitorJobID = monitor.string
            let expire = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.expireEvery)
                    await self?.expire(id)
                }
            }
            armed[id]?.tasks.append(expire)
            log.info("\(id) holds \(monitor.string) on \(range.lowerBound)-\(range.upperBound) Hz")
            await publishRadio(id)
        case .record(let trigger)?:
            let scope: RecordHub.Scope = !trigger.jobID.isEmpty ? .job(trigger.jobID)
                : !trigger.protocol.isEmpty ? .protocolNamed(trigger.protocol) : .all
            let stream = await jobs.hub.subscribe(scope: scope, sinceSeq: nil)
            let predicate = trigger.predicate
            entry.tasks.append(Task { [weak self] in
                for await record in stream {
                    guard !Task.isCancelled else { return }
                    guard matches(record, predicate) else { continue }
                    await self?.recordMatched(id, record)
                }
            })
            armed[id] = entry
        case .job?:
            let stream = await session.events(scope: .daemon)
            entry.tasks.append(Task { [weak self] in
                for await event in stream {
                    guard !Task.isCancelled else { return }
                    guard case .job(let job)? = event.body else { continue }
                    await self?.jobChanged(id, job)
                }
            })
            armed[id] = entry
        default:
            return
        }
    }

    /// Stops watching, and lets go of everything the automation started: its monitor, the
    /// recordings it runs and the channel it keeps of its own. Idempotent.
    func disarm(_ id: String) async {
        guard let entry = armed.removeValue(forKey: id) else { return }
        for task in entry.tasks { task.cancel() }
        if let monitor = entry.monitor { _ = await jobs.cancel(monitor) }
        for job in entry.records.values { _ = await jobs.cancel(job) }
        if let own = entry.ownChannel {
            await session.destroyChannel(id: own, by: Self.identity(entry.automation), engineAlreadyClosed: false)
        }
        log.info("\(id) disarmed")
    }

    /// The daemon is going down: the watching stops, and the automations stay on disk to be armed
    /// again at the next start. The jobs are left for the daemon's own shutdown, which ends a
    /// recording as a restart rather than a cancel.
    func stopAll() {
        for entry in armed.values {
            for task in entry.tasks { task.cancel() }
        }
        armed.removeAll()
    }

    /// The radio a carrier automation holds, as the store publishes it; nil for another `when`.
    func radio(_ id: String) -> Leyline_V1_AutomationRadio? {
        guard let entry = armed[id], entry.fold != nil else { return nil }
        return entry.radio
    }

    // MARK: Carriers

    private func heard(_ id: String, _ event: JobStore.HeldMonitorEvent) async {
        guard armed[id] != nil else { return }
        switch event {
        case .holding(let captureID, let detail):
            setRadio(id, .holding, detail)
            armed[id]?.radio.captureID = captureID.string
            await publishRadio(id)
        case .waiting(let detail):
            setRadio(id, .waiting, detail)
            await publishRadio(id)
        case .detection(let d):
            guard var fold = armed[id]?.fold else { return }
            let changes = fold.add(CarrierFold.Sighting(d), at: timing.now())
            armed[id]?.fold = fold
            await handle(id, changes)
        }
    }

    private func setRadio(_ id: String, _ state: Leyline_V1_AutomationRadio.State, _ detail: String) {
        guard var radio = armed[id]?.radio else { return }
        if radio.state != state { radio.sinceNs = timing.now() }
        radio.state = state
        radio.detail = detail
        armed[id]?.radio = radio
    }

    private func expire(_ id: String) async {
        guard var fold = armed[id]?.fold else { return }
        let changes = fold.expire(at: timing.now())
        armed[id]?.fold = fold
        guard !changes.isEmpty else { return }
        await handle(id, changes)
    }

    private func handle(_ id: String, _ changes: [CarrierFold.Change]) async {
        guard let entry = armed[id], case .carrier(let trigger)? = entry.automation.when.kind else { return }
        let edge = trigger.edge == .unspecified ? .up : trigger.edge
        for change in changes {
            let carrier = carrierProto(change.carrier, trigger)
            switch change.edge {
            case .up:
                await publishRadio(id)
                guard edge == .up || edge == .both else { continue }
                await fire(id, RadioFiring(event: carrierEvent(change, carrier, trigger), counts: true,
                                           carrier: change.carrier, edge: .up))
            case .down:
                await carrierWentDown(id, change.carrier)
                await publishRadio(id)
                guard edge == .down || edge == .both else { continue }
                await fire(id, RadioFiring(event: carrierEvent(change, carrier, trigger), counts: edge == .down,
                                           carrier: change.carrier, edge: .down))
            }
        }
    }

    private func fire(_ id: String, _ firing: RadioFiring) async {
        await store?.radioFired(id, firing)
    }

    /// A carrier gone: its recording ends after the action's hang, and a listen that held it goes
    /// to the strongest carrier still up, if any.
    private func carrierWentDown(_ id: String, _ carrier: CarrierFold.Carrier) async {
        guard let entry = armed[id] else { return }
        if let job = entry.records[carrier.id] {
            armed[id]?.records[carrier.id] = nil
            let hang = entry.automation.then.compactMap { action -> UInt32? in
                if case .record(let r)? = action.kind { return r.hangMs == 0 ? Self.defaultRecordHangMs : r.hangMs }
                return nil
            }.first ?? Self.defaultRecordHangMs
            let jobs = jobs
            Task {
                try? await Task.sleep(nanoseconds: UInt64(hang) * 1_000_000)
                _ = await jobs.cancel(job)
            }
        }
        guard let listening = entry.listening, listening.carrierID == carrier.id else { return }
        armed[id]?.listening = nil
        guard let next = entry.fold?.up.filter({ $0.id != carrier.id }).max(by: { $0.peakSNRDB < $1.peakSNRDB }),
              case .carrier(let trigger)? = entry.automation.when.kind
        else {
            // Nothing is up: a channel listen made of its own goes with the carrier, sink and
            // all, or it would play the empty frequency's noise until somebody stopped it. The
            // owner's channel stays where it was moved; it is theirs, with their squelch.
            if let own = entry.ownChannel, own == listening.channelID {
                armed[id]?.ownChannel = nil
                await session.destroyChannel(id: own, by: Self.identity(entry.automation), engineAlreadyClosed: false)
                log.info("\(id): \(fmt(carrier.centerHz)) went down; stopped listening")
            }
            return
        }
        let words = await tune(id, to: next, trigger)
        log.info("\(id): \(fmt(carrier.centerHz)) went down; \(words)")
    }

    private func carrierProto(_ c: CarrierFold.Carrier, _ trigger: Leyline_V1_CarrierTrigger) -> Leyline_V1_AutomationCarrier {
        var p = Leyline_V1_AutomationCarrier()
        p.centerHz = c.centerHz
        p.bandwidthHz = c.bandwidthHz
        p.peakSnrDb = c.peakSNRDB
        p.firstSeenNs = c.firstNs
        p.lastSeenNs = c.lastNs
        p.onAir = c.onAir
        p.channel = Self.planChannel(c.centerHz, trigger)?.name ?? ""
        return p
    }

    private func carrierEvent(_ change: CarrierFold.Change, _ carrier: Leyline_V1_AutomationCarrier,
                              _ trigger: Leyline_V1_CarrierTrigger) -> Leyline_V1_AutomationEvent
    {
        var event = Leyline_V1_AutomationEvent()
        event.atNs = timing.now()
        event.carrier = carrier
        event.edge = change.edge == .up ? .up : .down
        var place = fmt(Self.planChannel(carrier.centerHz, trigger)?.hz ?? carrier.centerHz)
        let names = [carrier.channel, trigger.band].filter { !$0.isEmpty }
        if !names.isEmpty { place += " (\(names.joined(separator: ", ")))" }
        let snr = String(format: "%.0f dB", carrier.peakSnrDb)
        switch change.edge {
        case .up:
            event.text = "carrier up at \(place), peak \(snr) SNR"
        case .down:
            event.text = "carrier down at \(place) after \(Self.seconds(change.carrier.heldNs)), on air \(Self.percent(carrier.onAir)), peak \(snr) SNR"
        }
        return event
    }

    private func publishRadio(_ id: String) async {
        guard var entry = armed[id] else { return }
        if case .carrier(let trigger)? = entry.automation.when.kind {
            entry.radio.carriers = (entry.fold?.up ?? []).map { carrierProto($0, trigger) }
        }
        entry.radio.listenChannelID = entry.listening?.channelID.string ?? ""
        entry.radio.listenHz = entry.listening?.hz ?? 0
        entry.radio.recordJobIds = entry.records.values.map(\.string).sorted()
        armed[id]?.radio = entry.radio
        await store?.radioChanged(id, entry.radio)
    }

    static func planChannel(_ hz: UInt64, _ trigger: Leyline_V1_CarrierTrigger) -> Leyline_V1_PlanChannel? {
        var best: Leyline_V1_PlanChannel?
        var bestDiff = channelToleranceHz + 1
        for c in trigger.channels {
            let diff = c.hz > hz ? c.hz - hz : hz - c.hz
            if diff < bestDiff {
                best = c
                bestDiff = diff
            }
        }
        return best
    }

    // MARK: Records and jobs

    private func recordMatched(_ id: String, _ record: Leyline_V1_DecodeRecord) async {
        guard armed[id] != nil else { return }
        var event = Leyline_V1_AutomationEvent()
        event.atNs = timing.now()
        event.recordID = record.recordID
        event.jobID = record.jobID
        var words = [record.protocol.isEmpty ? "a record" : "a \(record.protocol) record"]
        if !record.deviceID.isEmpty { words.append("from \(record.deviceID)") }
        if !record.kind.isEmpty { words.append("(\(record.kind))") }
        event.text = words.joined(separator: " ") + " matched"
        await fire(id, RadioFiring(event: event, record: record))
    }

    private func jobChanged(_ id: String, _ job: Leyline_V1_Job) async {
        guard let entry = armed[id], case .job(let trigger)? = entry.automation.when.kind else { return }
        if !trigger.jobID.isEmpty, job.jobID != trigger.jobID { return }
        if !trigger.kind.isEmpty, Self.kind(job) != trigger.kind { return }
        let states: [Leyline_V1_JobState] = trigger.states.isEmpty ? [.completed, .cancelled, .failed] : trigger.states
        guard states.contains(job.state) else { return }
        let key = "\(job.jobID)/\(job.state.rawValue)"
        guard !entry.seen.contains(key) else { return }
        armed[id]?.seen.insert(key)
        var event = Leyline_V1_AutomationEvent()
        event.atNs = timing.now()
        event.jobID = job.jobID
        event.text = "the \(Self.kind(job)) job \(job.jobID) is \(Self.stateWord(job.state))"
            + (job.statusDetail.isEmpty ? "" : ": \(job.statusDetail)")
        await fire(id, RadioFiring(event: event, job: job))
    }

    static func kind(_ job: Leyline_V1_Job) -> String {
        switch job.config {
        case .scan?: "scan"
        case .decode?: "decode"
        case .record?: "record"
        case .monitor?: "monitor"
        case .watch?: "watch"
        case nil: "job"
        }
    }

    static func stateWord(_ state: Leyline_V1_JobState) -> String {
        switch state {
        case .running: "running"
        case .degraded: "degraded"
        case .completed: "completed"
        case .cancelled: "cancelled"
        case .failed: "failed"
        default: "in an unknown state"
        }
    }

    // MARK: The actions

    /// Carries out the radio actions of one firing, in order; the store folds the wake. A carrier's
    /// down edge listens to and records nothing.
    func act(_ automation: Leyline_V1_Automation, _ firing: RadioFiring) async -> ActionsDone {
        var done = ActionsDone()
        let id = automation.automationID
        for action in automation.then {
            switch action.kind {
            case .listen(let listen)?:
                guard firing.edge == .up, let carrier = firing.carrier, case .carrier(let trigger)? = automation.when.kind else { continue }
                done.summaries.append(await listenAction(id, carrier, trigger, policy: listen.policy))
            case .record(let record)?:
                guard firing.edge == .up, let carrier = firing.carrier, case .carrier(let trigger)? = automation.when.kind else { continue }
                done.summaries.append(await recordAction(id, carrier, trigger, record))
            case .note(let note)?:
                let line = render(note.template, automation, firing)
                do {
                    _ = try await notes.append(note.name, text: line)
                    done.summaries.append("noted in \(note.name)")
                } catch {
                    let e = (error as? EngineError) ?? .internalError("\(error)", target: note.name)
                    done.summaries.append("could not note in \(note.name): \(e.message)")
                    if done.error == nil { done.error = e }
                }
            case .notify(let notify)?:
                let notifier = notifier
                let event = firing.event
                Task { await notifier.fire(event, automation: automation, notify) }
                if case .webhook(let url)? = notify.target {
                    done.summaries.append("sent it to \(url)")
                } else {
                    done.summaries.append("posted a notification")
                }
            case .wake?, nil:
                continue
            }
        }
        await publishRadio(id)
        return done
    }

    private func listenAction(_ id: String, _ carrier: CarrierFold.Carrier, _ trigger: Leyline_V1_CarrierTrigger,
                              policy: Leyline_V1_ListenPolicy) async -> String
    {
        guard let entry = armed[id] else { return "did not listen: the automation is not watching" }
        if let held = entry.listening, entry.fold?.up.contains(where: { $0.id == held.carrierID }) == true {
            switch policy {
            case .listenStrongest where carrier.peakSNRDB > held.peakSNRDB:
                break
            case .listenStrongest:
                return "listen stays on \(fmt(held.hz)), the stronger"
            default:
                return "listen stays on \(fmt(held.hz)), the first up"
            }
        }
        return await tune(id, to: carrier, trigger)
    }

    /// Puts the owner's channel on the carrier, or the automation's own when the owner has none on
    /// the capture: the owner is whoever started the conversation, else whoever made the
    /// automation.
    private func tune(_ id: String, to carrier: CarrierFold.Carrier, _ trigger: Leyline_V1_CarrierTrigger) async -> String {
        guard let entry = armed[id] else { return "did not listen: the automation is not watching" }
        let automation = entry.automation
        let me = Self.identity(automation)
        guard let captureID = CaptureID(string: entry.radio.captureID),
              let centre = await session.captureEngine(captureID)?.snapshot.centerHz
        else { return "did not listen: the automation holds no capture" }
        let hz = Self.planChannel(carrier.centerHz, trigger)?.hz ?? carrier.centerHz
        let mode = trigger.mode == .unspecified ? Leyline_V1_DemodMode.nfm : trigger.mode
        let offset = Int64(hz) - Int64(centre)
        // The starter's channel first, then the maker's: the assistant's own kept channel is what
        // the person hears when it tuned for them, and a second channel beside it would play
        // twice.
        var owners = [automation.createdBy.clientID]
        if !automation.conversationID.isEmpty, let started = await starter(automation.conversationID), !started.clientID.isEmpty,
           started.clientID != automation.createdBy.clientID
        {
            owners.insert(started.clientID, at: 0)
        }
        var ownerID = owners[0]
        var theirs: ChannelID?
        for owner in owners where !owner.isEmpty {
            if let found = await session.channelsOwned(by: owner, on: captureID).first {
                ownerID = owner
                theirs = found
                break
            }
        }
        var channel: ChannelID
        var words: String
        if let theirs {
            if let failure = await write(theirs, offset: offset, mode: mode, by: me) {
                return "did not listen: \(failure.message)"
            }
            channel = theirs
            words = "moved \(ownerID)'s channel to \(fmt(hz))"
        } else if let own = entry.ownChannel, await session.channel(own, isOn: captureID) {
            if let failure = await write(own, offset: offset, mode: mode, by: me) {
                return "did not listen: \(failure.message)"
            }
            channel = own
            words = "listening on \(fmt(hz)) on its own channel"
        } else {
            if let old = entry.ownChannel {
                await session.destroyChannel(id: old, by: me, engineAlreadyClosed: false)
            }
            do {
                let made = try await session.createChannel(captureID: captureID, offsetHz: offset, bandwidthHz: 0, mode: mode,
                                                           persistent: true, requiredHz: 0, by: me)
                guard let made = ChannelID(string: made.channelID) else { return "did not listen: the channel has no id" }
                channel = made
                armed[id]?.ownChannel = made
                words = "listening on \(fmt(hz)) on a channel of its own"
                var sink = Leyline_V1_Sink()
                sink.systemAudio = Leyline_V1_SystemAudioSink()
                do {
                    _ = try await session.attachSink(channelID: made, request: sink, by: me)
                } catch {
                    words += ", with no sound: \((error as? EngineError)?.message ?? "\(error)")"
                }
            } catch {
                return "did not listen: \((error as? EngineError)?.message ?? "\(error)")"
            }
        }
        armed[id]?.listening = Listening(channelID: channel, carrierID: carrier.id, hz: hz, peakSNRDB: carrier.peakSNRDB)
        log.info("\(id): \(words)")
        return words
    }

    private func write(_ channel: ChannelID, offset: Int64, mode: Leyline_V1_DemodMode, by me: ClientContext) async -> EngineError? {
        var w = Leyline_V1_ParamWrite()
        w.targetID = channel.string
        w.offsetHz = offset
        if let failure = await session.applyWrite(w, by: me) { return failure }
        var m = Leyline_V1_ParamWrite()
        m.targetID = channel.string
        m.mode = mode
        return await session.applyWrite(m, by: me)
    }

    private func recordAction(_ id: String, _ carrier: CarrierFold.Carrier, _ trigger: Leyline_V1_CarrierTrigger,
                              _ action: Leyline_V1_RecordAction) async -> String
    {
        guard let entry = armed[id] else { return "did not record: the automation is not watching" }
        var running: [Int: JobID] = [:]
        for (carrierID, job) in entry.records where await jobs.jobIsLive(job) {
            running[carrierID] = job
        }
        armed[id]?.records = running
        guard running.count < Self.maxRecordings else {
            return "did not record: \(Self.maxRecordings) recordings are running, the most one automation starts"
        }
        var config = Leyline_V1_RecordConfig()
        config.frequencyHz = Self.planChannel(carrier.centerHz, trigger)?.hz ?? carrier.centerHz
        config.mode = trigger.mode == .unspecified ? .nfm : trigger.mode
        config.gate = .squelch
        config.deviceID = trigger.deviceID
        do {
            let job = try await jobs.startRecord(config: config, by: Self.identity(entry.automation))
            guard let jobID = JobID(string: job.jobID) else { return "did not record: the job has no id" }
            armed[id]?.records[carrier.id] = jobID
            // Not one of the automation's tasks: a cancel ends the recording, and what it kept is
            // still the automation's to list.
            Task { [weak self] in await self?.listWhenKept(id, jobID) }
            return "recording \(job.jobID)"
        } catch {
            return "did not record: \((error as? EngineError)?.message ?? "\(error)")"
        }
    }

    /// How often a recording's end is looked for.
    static let recordingPoll: Duration = .milliseconds(250)

    /// Waits for a recording the automation started to end, and lists it on the automation
    /// (`recording_ids`) when it was kept: one that heard nothing is gone before its job ends.
    private func listWhenKept(_ id: String, _ job: JobID) async {
        while await jobs.jobIsLive(job) {
            try? await Task.sleep(for: Self.recordingPoll)
        }
        guard await isKeptRecording(job.string) else { return }
        await store?.recordingKept(id, jobID: job.string)
    }

    /// Whether a recording of this job is on disk.
    func isKeptRecording(_ jobID: String) async -> Bool {
        await jobs.recordings.manifest(jobID: jobID) != nil
    }

    // MARK: The note's template

    /// The template with each known field filled from the event; a field the event has not is
    /// "-", and one the template invents is left as written. One line.
    func render(_ template: String, _ automation: Leyline_V1_Automation, _ firing: RadioFiring) -> String {
        let fields = Self.fields(automation, firing, timeZone: timing.timeZone)
        let source = template.isEmpty ? "{time} {event}" : template
        var out = ""
        var rest = Substring(source)
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            guard let close = rest[open...].firstIndex(of: "}") else { break }
            let name = String(rest[rest.index(after: open) ..< close])
            if let value = fields[name] {
                out += value
            } else {
                out += rest[open ... close]
            }
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return out.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    static func fields(_ automation: Leyline_V1_Automation, _ firing: RadioFiring, timeZone: TimeZone) -> [String: String] {
        let event = firing.event
        let date = Date(timeIntervalSince1970: Double(event.atNs) / 1e9)
        func formatted(_ format: String) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = timeZone
            f.dateFormat = format
            return f.string(from: date)
        }
        var fields: [String: String] = [
            "time": formatted("HH:mm:ss"), "date": formatted("yyyy-MM-dd"), "automation": automation.name, "event": event.text,
            "frequency": "-", "mhz": "-", "band": "-", "channel": "-", "snr": "-", "held": "-", "on_air": "-", "edge": "-",
            "record": "-", "job": "-", "state": "-",
        ]
        if event.hasCarrier, case .carrier(let trigger)? = automation.when.kind {
            let c = event.carrier
            let hz = planChannel(c.centerHz, trigger)?.hz ?? c.centerHz
            fields["frequency"] = fmt(hz)
            fields["mhz"] = String(format: "%.4f", Double(hz) / 1e6)
            if !trigger.band.isEmpty { fields["band"] = trigger.band }
            if !c.channel.isEmpty { fields["channel"] = c.channel }
            fields["snr"] = String(format: "%.0f dB", c.peakSnrDb)
            fields["held"] = seconds(c.lastSeenNs - c.firstSeenNs)
            fields["on_air"] = percent(c.onAir)
            fields["edge"] = event.edge == .down ? "down" : "up"
        }
        if !event.recordID.isEmpty { fields["record"] = event.recordID }
        if !event.jobID.isEmpty { fields["job"] = event.jobID }
        if let job = firing.job { fields["state"] = stateWord(job.state) }
        return fields
    }

    // MARK: Words

    static func seconds(_ ns: Int64) -> String { String(format: "%.1f s", Double(max(0, ns)) / 1e9) }
    static func percent(_ fraction: Double) -> String { String(format: "%.0f%%", fraction * 100) }
}

/// A frequency as every line the daemon writes for people has it.
private func fmt(_ hz: UInt64) -> String { CapturePlanner.fmt(hz) }
