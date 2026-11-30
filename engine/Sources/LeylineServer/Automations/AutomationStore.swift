// SPDX-License-Identifier: GPL-3.0-or-later

// The automations: rules the daemon keeps and carries out itself, with nobody connected
// (automation.proto; docs/plans/automation.md, AU-2; docs/dev/engine-internals.md, "Automations").
//
// An automation is a `when` (a schedule, today), a `then` (a wake, today) and two limits, an
// expiry and a most number of firings. The store keeps every automation in
// `<store>/automations.json`, written whole on every change and read at start, so one survives
// the client that made it, the worker and a restart. A tick, once a second in the daemon and by
// hand in a test, fires what is due, ends what reached a limit and retries the wakes that wait.
//
// A wake starts a turn in the automation's conversation, as the daemon (`ConversationStore.wake`).
// A conversation that is not IDLE cannot take one, so the wake waits in `pending_wake`: one per
// automation, the events of later firings folded into it (the newest `keptEvents`, with a count of
// the rest), and it goes the next time the conversation is idle, which the conversation store's
// events say (`conversationChanged`) and the tick checks. A question in a woken turn holds the
// conversation WAITING, so it holds the wakes behind it too. A conversation that ends or is
// deleted cancels its automations.
//
// Times are the daemon's wall clock (`WallClock.nowNs`, which `--wall-clock` shifts by a constant)
// so an automation's times read like every other time the daemon shows; a schedule's intervals
// are unaffected by the shift, and a daily time is local to the same shifted clock.

import EngineCore
import Foundation
import LeylineProto
import Logging
import SwiftProtobuf

actor AutomationStore {
    /// The clock and the tick: a test passes a clock of its own and no tick, and calls `tick()`.
    struct Timing: Sendable {
        var now: @Sendable () -> Int64 = { WallClock.nowNs() }
        var tickEvery: Duration? = .seconds(1)
        var timeZone: TimeZone = .current
    }

    /// What a wake asks of the conversation store.
    struct WakeRequest: Sendable {
        var conversationID: String
        var text: String
        var origin: Leyline_V1_MessageOrigin
        var automationID: String
    }

    /// What became of a wake.
    enum WakeOutcome: Sendable, Equatable {
        /// The turn has begun.
        case delivered
        /// The conversation is not idle: the wake waits, and the words say why.
        case busy(String)
        /// The conversation has ended or been deleted: the automation is cancelled.
        case gone(String)
        /// The turn could not begin (no key, a worker that would not start): the wake is dropped.
        case failed(EngineError)
    }

    typealias Waker = @Sendable (WakeRequest) async -> WakeOutcome
    /// The conversation's state, nil when the daemon keeps no conversation by that id.
    typealias ConversationLookup = @Sendable (String) async -> Leyline_V1_ConversationState?
    /// Publishes an automation on the event plane (`SessionStore.publishAutomation`).
    typealias Publisher = @Sendable (Leyline_V1_Automation, UInt64, ClientContext) async -> Void

    static let fileName = "automations.json"
    static let defaultLastsMs: Int64 = 24 * 3_600_000
    static let maxLastsMs: Int64 = 7 * 24 * 3_600_000
    static let defaultMaxFirings: UInt32 = 100
    static let minEveryMs: Int64 = 60_000
    static let perConversation = 8
    static let keptEvents = 20
    static let maxNoteCharacters = 4000
    static let maxNameCharacters = 100
    /// How many recordings an automation lists, the newest kept (`recording_ids`).
    static let maxRecordingIDs = 200
    /// How long an ended automation stays listed.
    static let keptEndedNs: Int64 = 7 * 86_400 * 1_000_000_000
    /// A firing this much after it was due says it was late (the daemon was not running).
    static let lateAfterNs: Int64 = 60 * 1_000_000_000

    private let path: String
    private let timing: Timing
    private let wake: Waker
    private let lookup: ConversationLookup
    private let publish: Publisher
    /// The radio side: what watches a radio `when` and carries out listen, record, note and
    /// notify. Nil in a test of the clock alone, where only a wake does anything.
    private var runtime: AutomationRuntime?
    private var automations: [String: Leyline_V1_Automation] = [:]
    /// Bumps on every change, so the event plane can drop a publish a newer one overtook.
    private var version: UInt64 = 0
    /// Conversations a wake is on its way to: one at a time each, across the suspension.
    private var delivering: Set<String> = []
    private var ticker: Task<Void, Never>?
    /// The recordings each automation was running when the last daemon went, read at `load()`: the
    /// ones its restart repair kept are listed at `start()`.
    private var runningAtLoad: [String: [String]] = [:]
    private let log = Logger(label: "leyline.automations")

    init(path: String, timing: Timing = Timing(), wake: @escaping Waker, lookup: @escaping ConversationLookup,
         publish: @escaping Publisher)
    {
        self.path = path
        self.timing = timing
        self.wake = wake
        self.lookup = lookup
        self.publish = publish
    }

    /// `<store>/automations.json`.
    static func path(inStore storePath: String) -> String { storePath + "/" + fileName }

    /// Gives the store its radio side, before `start()`.
    func attach(runtime: AutomationRuntime) {
        self.runtime = runtime
    }

    // MARK: Lifetime

    /// Reads the kept automations, before the daemon serves. Those that ended more than
    /// `keptEndedNs` ago are dropped. A file that cannot be read is left where it is and the daemon
    /// starts with none.
    func load() {
        sweepPrivateFileTemporaries(of: path)
        guard let data = FileManager.default.contents(atPath: path) else { return }
        var options = JSONDecodingOptions()
        options.ignoreUnknownFields = true
        guard let kept = try? Leyline_V1_ListAutomationsResponse(jsonUTF8Bytes: data, options: options) else {
            log.error("\(path) is not a list of automations; starting with none and leaving the file as it is")
            return
        }
        for var automation in kept.automations where !automation.automationID.isEmpty {
            if !automation.radio.recordJobIds.isEmpty {
                runningAtLoad[automation.automationID] = automation.radio.recordJobIds
            }
            // The radio it held was the last daemon's; `start()` holds it again.
            automation.clearRadio()
            automations[automation.automationID] = automation
        }
        dropOldEnded()
        let active = automations.values.filter { $0.state == .automationActive }.count
        if !automations.isEmpty {
            log.info("loaded \(automations.count) automations from \(path), \(active) active")
        }
    }

    /// Arms every active automation whose `when` is on the radio, so a carrier automation holds
    /// its range again after a restart, and starts the tick, unless the timing has none.
    func start() async {
        if let runtime {
            // A recording the last daemon was making when it went ends there, and the restart
            // repair keeps it if it heard anything.
            for (id, jobs) in runningAtLoad.sorted(by: { $0.key < $1.key }) {
                for job in jobs where await runtime.isKeptRecording(job) {
                    await recordingKept(id, jobID: job)
                }
            }
            runningAtLoad = [:]
            for automation in list().reversed() where automation.state == .automationActive && Self.isRadio(automation.when) {
                await runtime.arm(automation)
            }
        }
        guard ticker == nil, let every = timing.tickEvery else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled else { return }
                await self?.tick()
            }
        }
    }

    /// Stops the tick, for the daemon's shutdown. What is kept is on disk already.
    func stop() async {
        ticker?.cancel()
        ticker = nil
        await runtime?.stopAll()
    }

    // MARK: Reads

    /// Every automation kept, newest first.
    func list() -> [Leyline_V1_Automation] {
        automations.values.sorted {
            $0.createdAtNs != $1.createdAtNs ? $0.createdAtNs > $1.createdAtNs : $0.automationID > $1.automationID
        }
    }

    func get(_ id: String) throws -> Leyline_V1_Automation {
        guard let automation = automations[id] else {
            throw EngineError.invalidArgument("there is no automation called \(id); ListAutomations lists them", target: id)
        }
        return automation
    }

    // MARK: Client actions

    /// Checks the request, fills in the defaults and keeps the automation ACTIVE.
    func create(_ request: Leyline_V1_CreateAutomationRequest, by client: ClientContext) async throws -> Leyline_V1_Automation {
        let now = timing.now()
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw EngineError.invalidArgument("an automation needs a name", target: "name") }
        guard name.count <= Self.maxNameCharacters else {
            throw EngineError.invalidArgument("the name is longer than \(Self.maxNameCharacters) characters", target: "name")
        }
        guard request.lastsMs >= 0, request.lastsMs <= Self.maxLastsMs else {
            throw EngineError.invalidArgument("an automation lasts at most 7 days (lasts_ms \(Self.maxLastsMs))", target: "lasts_ms")
        }
        let lastsMs = request.lastsMs == 0 ? Self.defaultLastsMs : request.lastsMs
        let expires = now + lastsMs * 1_000_000
        let maxFirings = request.maxFirings == 0 ? Self.defaultMaxFirings : request.maxFirings
        try Self.validate(request.when, now: now, expires: expires)
        try Self.validate(request.then, when: request.when)
        try await runtime?.check(request.when)

        let conversationID = request.conversationID
        let wakes = request.then.contains { if case .wake? = $0.kind { true } else { false } }
        if wakes, conversationID.isEmpty {
            throw EngineError.invalidArgument("a wake needs the conversation it starts a turn in (conversation_id)",
                                              target: "conversation_id")
        }
        if !conversationID.isEmpty {
            guard let state = await lookup(conversationID) else {
                throw EngineError.invalidArgument("there is no conversation called \(conversationID)", target: conversationID)
            }
            guard state != .conversationEnded, state != .conversationFailed else {
                throw EngineError.failedPrecondition("\(conversationID) has ended; an automation needs a conversation that is going on",
                                                     target: conversationID)
            }
            // Checked after the lookup's suspension, so two creates at once cannot both take the last place.
            let held = automations.values.filter { $0.conversationID == conversationID && $0.state == .automationActive }.count
            guard held < Self.perConversation else {
                throw EngineError.failedPrecondition(
                    "\(conversationID) already has \(Self.perConversation) active automations, the most a conversation holds; cancel one first",
                    target: conversationID)
            }
        }

        var automation = Leyline_V1_Automation()
        automation.automationID = "auto_" + ULID().string
        automation.name = name
        automation.createdBy = client.proto
        automation.createdAtNs = now
        automation.conversationID = conversationID
        automation.when = request.when
        automation.then = request.then
        automation.expiresAtNs = expires
        automation.maxFirings = maxFirings
        automation.state = .automationActive
        automation.nextFireAtNs = Self.firstFire(of: automation.when, after: now, timeZone: timing.timeZone)
        automations[automation.automationID] = automation
        let whose = conversationID.isEmpty ? "" : " for \(conversationID)"
        log.info("\(client.kind) \(client.label) created \(automation.automationID) \"\(name)\"\(whose): \(Self.describe(automation.when, timeZone: timing.timeZone))")
        await commit(automation.automationID, by: client)
        if Self.isRadio(automation.when) { await runtime?.arm(automation) }
        return automations[automation.automationID] ?? automation
    }

    /// Ends the automation CANCELLED and drops a wake that waits. One already ended is returned
    /// as it is.
    func cancel(_ id: String, by client: ClientContext) async throws -> Leyline_V1_Automation {
        let automation = try get(id)
        guard automation.state == .automationActive else { return automation }
        end(id, .cancelled, "cancelled by \(client.kind) \(client.label)", by: client)
        log.info("\(client.kind) \(client.label) cancelled \(id)")
        await commit(id, by: client)
        return try get(id)
    }

    // MARK: The clock

    /// Ends what has expired, fires what is due, drops what ended long ago and retries the wakes
    /// that wait. The daemon's ticker calls it once a second; a test calls it after moving its clock.
    func tick() async {
        let now = timing.now()
        var changed: [String] = []
        for id in automations.keys.sorted() {
            guard let automation = automations[id], automation.state == .automationActive else { continue }
            if now >= automation.expiresAtNs {
                end(id, .expired, "it expired, as set when it was made", by: nil)
                changed.append(id)
                continue
            }
            guard automation.nextFireAtNs != 0, automation.nextFireAtNs <= now else { continue }
            await fire(id, due: automation.nextFireAtNs, now: now)
            changed.append(id)
        }
        // The wakes are offered before the firings are written and published, so what a firing
        // left waiting says why as soon as anybody can read it.
        for conversationID in Set(automations.values.filter(\.hasPendingWake).map(\.conversationID)).sorted() {
            await deliverPending(to: conversationID)
        }
        for id in changed { await commit(id, by: .daemon) }
        if dropOldEnded() { save() }
    }

    /// Hears a conversation change: an idle one is offered the wakes that wait for it, and one
    /// that has ended cancels its automations.
    func conversationChanged(_ conversationID: String, state: Leyline_V1_ConversationState) async {
        switch state {
        case .conversationIdle:
            await deliverPending(to: conversationID)
        case .conversationEnded, .conversationFailed:
            await conversationGone(conversationID, "its conversation \(state == .conversationEnded ? "was ended" : "failed")")
        default:
            break
        }
    }

    /// Hears that a conversation was deleted.
    func conversationDeleted(_ conversationID: String) async {
        await conversationGone(conversationID, "its conversation was deleted")
    }

    // MARK: Firing

    /// Fires a due schedule: works out the next time and carries out the firing. The wake itself
    /// goes in `deliverPending`.
    private func fire(_ id: String, due: Int64, now: Int64) async {
        guard var automation = automations[id] else { return }
        var text = "the schedule fired (\(Self.describe(automation.when, timeZone: timing.timeZone)))"
        if now - due > Self.lateAfterNs {
            text += ", late: it was due at \(Self.clock(due, timeZone: timing.timeZone)) and the daemon was not running"
        }
        var event = Leyline_V1_AutomationEvent()
        event.atNs = now
        event.text = text
        automation.nextFireAtNs = Self.nextFire(of: automation.when, due: due, now: now, timeZone: timing.timeZone)
        automations[id] = automation
        await carryOut(id, RadioFiring(event: event), now: now)
    }

    /// Hears a radio `when` fire (`AutomationRuntime`): carries the firing out, and offers its wake
    /// to the conversation at once rather than at the next tick.
    func radioFired(_ id: String, _ firing: RadioFiring) async {
        guard let automation = automations[id], automation.state == .automationActive else { return }
        let now = timing.now()
        if now >= automation.expiresAtNs {
            end(id, .expired, "it expired, as set when it was made", by: nil)
            await commit(id, by: .daemon)
            return
        }
        await carryOut(id, firing, now: now)
        await commit(id, by: .daemon)
        if automations[id]?.hasPendingWake == true { await deliverPending(to: automation.conversationID) }
    }

    /// Hears that a recording the automation's record action made was kept, and lists it, newest
    /// last and at most `maxRecordingIDs`. An automation that has ended since still lists it.
    func recordingKept(_ id: String, jobID: String) async {
        guard var automation = automations[id] else { return }
        let uri = "ley://recordings/\(jobID)"
        guard !automation.recordingIds.contains(uri) else { return }
        automation.recordingIds.append(uri)
        if automation.recordingIds.count > Self.maxRecordingIDs {
            automation.recordingIds.removeFirst(automation.recordingIds.count - Self.maxRecordingIDs)
        }
        automations[id] = automation
        await commit(id, by: .daemon)
    }

    /// Hears what a carrier automation's radio is doing, and publishes it with the automation.
    func radioChanged(_ id: String, _ radio: Leyline_V1_AutomationRadio) async {
        guard var automation = automations[id], automation.state == .automationActive, automation.radio != radio else { return }
        automation.radio = radio
        automations[id] = automation
        await commit(id, by: .daemon)
    }

    /// One firing: counted when it counts, the radio's actions carried out, its event (with what
    /// they did) folded into the wake, the result kept, and the automation ended if this was its
    /// last firing. The caller commits.
    private func carryOut(_ id: String, _ firing: RadioFiring, now: Int64) async {
        guard var automation = automations[id], automation.state == .automationActive else { return }
        if firing.counts {
            automation.firings += 1
            automation.lastFiredAtNs = now
            // Kept before the actions suspend, so a firing that lands meanwhile counts after this one.
            automations[id] = automation
        }
        var event = firing.event
        var summaries: [String] = []
        var error: EngineError?
        let acts = automation.then.contains { if case .wake? = $0.kind { false } else { $0.kind != nil } }
        if acts {
            if let runtime {
                let done = await runtime.act(automation, firing)
                summaries = done.summaries
                error = done.error
            } else {
                summaries = ["no radio side here to carry out its actions"]
            }
            // The actions suspend, and the automation may have been cancelled or fired again meanwhile.
            guard let current = automations[id] else { return }
            automation = current
        }
        if !summaries.isEmpty { event.text += ": " + summaries.joined(separator: ", ") }
        let wakes = automation.then.contains(where: { if case .wake? = $0.kind { true } else { false } })
        // Whether the conversation can take the wake, read before the wake is folded in: the
        // pending wake and the words saying why it waits appear together, never a pending wake
        // that still reads "fired" while the offer is on its way (`deliverPending` suspends).
        var waits: String?
        if wakes, let state = await lookup(automation.conversationID),
           case .busy(let why)? = ConversationStore.wakeOutcome(blockedBy: state)
        {
            waits = "the wake waits: \(why)"
            guard let current = automations[id] else { return }
            automation = current
        }
        if wakes, automation.state == .automationActive {
            Self.fold(event, into: &automation.pendingWake)
            summaries.append("a wake for \(automation.conversationID)")
        }
        var result = Leyline_V1_FiringResult()
        result.atNs = now
        result.summary = summaries.isEmpty ? "fired" : "fired: " + summaries.joined(separator: ", ")
        if let waits, automation.hasPendingWake { result.summary = waits }
        if let error { result.error = ProtoMapping.errorDetail(error) }
        automation.lastResult = result
        automations[id] = automation
        log.info("\(id) fired (\(automation.firings) of \(automation.maxFirings)): \(event.text)")
        guard automation.state == .automationActive else { return }
        if case .onceAtNs? = automation.when.schedule.kind {
            end(id, .once, "its one time came", by: nil)
        } else if firing.counts, automation.firings >= automation.maxFirings {
            end(id, .maxFirings, "it fired \(automation.maxFirings) times, its most", by: nil)
        }
    }

    /// Adds an event to the wake, keeping the newest `keptEvents` and counting the rest.
    static func fold(_ event: Leyline_V1_AutomationEvent, into pending: inout Leyline_V1_PendingWake) {
        pending.events.append(event)
        if pending.events.count > keptEvents {
            let excess = pending.events.count - keptEvents
            pending.events.removeFirst(excess)
            pending.dropped += UInt32(excess)
        }
    }

    // MARK: Waking

    /// Offers the conversation the oldest wake that waits for it. One at a time: a wake that goes
    /// in starts a turn, and the next waits for that turn to end.
    private func deliverPending(to conversationID: String) async {
        guard !delivering.contains(conversationID) else { return }
        let waiting = automations.values.filter { $0.conversationID == conversationID && $0.hasPendingWake }
        guard let next = waiting.min(by: { Self.oldest($0) < Self.oldest($1) }) else { return }
        let id = next.automationID
        let request = WakeRequest(conversationID: conversationID, text: wakeText(next), origin: Self.origin(of: next.when),
                                  automationID: id)
        delivering.insert(conversationID)
        let outcome = await wake(request)
        delivering.remove(conversationID)
        // The automation may have been cancelled while the wake was on its way.
        guard var automation = automations[id] else { return }
        var result = automation.hasLastResult ? automation.lastResult : Leyline_V1_FiringResult()
        result.atNs = timing.now()
        switch outcome {
        case .delivered:
            automation.clearPendingWake()
            result.summary = "woke \(conversationID)"
            result.clearError()
            log.info("\(id) woke \(conversationID)")
        case .busy(let why):
            // Said once per firing, not on every retry.
            let summary = "the wake waits: \(why)"
            guard automation.lastResult.summary != summary else { return }
            result.summary = summary
        case .gone(let why):
            automations[id] = automation
            await conversationGone(conversationID, why)
            return
        case .failed(let error):
            automation.clearPendingWake()
            result.summary = "the wake could not start a turn"
            result.error = ProtoMapping.errorDetail(error)
            log.warning("\(id): the wake to \(conversationID) failed: \(error.code): \(error.message)")
        }
        automation.lastResult = result
        automations[id] = automation
        await commit(id, by: .daemon)
        // A wake that went in has started a turn and a busy conversation is busy for every wake;
        // only after a failed one is the next offered now.
        if case .failed = outcome { await deliverPending(to: conversationID) }
    }

    /// The block a woken turn begins with: which automation, the note it carries, what happened
    /// and what else it did (docs/dev/engine-internals.md, "Automations").
    func wakeText(_ automation: Leyline_V1_Automation) -> String {
        let zone = timing.timeZone
        let name = Self.plain(automation.name)
        var lines = ["<wake automation=\"\(automation.automationID)\" name=\"\(name.replacingOccurrences(of: "\"", with: "'"))\">"]
        lines.append("The daemon started this turn, not the user: your automation \"\(name)\" fired.")
        let note = automation.then.compactMap { action -> String? in
            if case .wake(let wake)? = action.kind { return wake.note }
            return nil
        }.first ?? ""
        lines.append("Your note: " + (note.isEmpty ? "(none)" : Self.plain(note)))
        let pending = automation.pendingWake
        let count = pending.events.count + Int(pending.dropped)
        lines.append("What happened (\(count == 1 ? "1 event" : "\(count) events"), oldest first):")
        if pending.dropped > 0 {
            lines.append("- \(pending.dropped) earlier \(pending.dropped == 1 ? "event" : "events") not listed")
        }
        for event in pending.events {
            lines.append("- \(Self.clock(event.atNs, timeZone: zone)) \(Self.plain(event.text))")
        }
        let others = automation.then.compactMap { Self.word(for: $0) }
        if others.isEmpty {
            lines.append("It also did: nothing else; waking you is its only action.")
        } else {
            lines.append("It also does, each time: \(others.joined(separator: ", ")); what each did is after its event.")
        }
        var limits = "Firing \(automation.firings) of at most \(automation.maxFirings)"
        switch automation.state {
        case .automationActive:
            limits += "; it expires \(Self.clock(automation.expiresAtNs, timeZone: zone))"
            if automation.nextFireAtNs != 0 { limits += " and fires next \(Self.clock(automation.nextFireAtNs, timeZone: zone))" }
            limits += "."
        default:
            limits += "; it has ended: \(automation.ended.message)."
        }
        lines.append(limits)
        lines.append("</wake>")
        return lines.joined(separator: "\n")
    }

    // MARK: Ending

    /// Cancels every active automation of a conversation that has gone, and drops their wakes.
    private func conversationGone(_ conversationID: String, _ why: String) async {
        var changed: [String] = []
        for (id, automation) in automations where automation.conversationID == conversationID {
            if automation.state == .automationActive {
                end(id, .conversationGone, why, by: nil)
                changed.append(id)
            } else if automation.hasPendingWake {
                automations[id]?.clearPendingWake()
                changed.append(id)
            }
        }
        if !changed.isEmpty { log.info("\(conversationID): \(why); cancelled \(changed.count) automations") }
        for id in changed.sorted() { await commit(id, by: .daemon) }
    }

    /// Marks the automation ended. A cancel drops its waiting wake; a limit keeps it, so what the
    /// last firings caught still reaches the conversation.
    private func end(_ id: String, _ reason: Leyline_V1_AutomationEnd.Reason, _ message: String, by client: ClientContext?) {
        guard var automation = automations[id] else { return }
        automation.state = (reason == .cancelled || reason == .conversationGone) ? .automationCancelled : .automationCompleted
        var ended = Leyline_V1_AutomationEnd()
        ended.reason = reason
        ended.message = message
        ended.atNs = timing.now()
        if let client { ended.by = client.proto }
        automation.ended = ended
        automation.nextFireAtNs = 0
        automation.clearRadio()
        if automation.state == .automationCancelled { automation.clearPendingWake() }
        automations[id] = automation
    }

    // MARK: Internals

    /// Keeps the file whole and publishes the automation.
    private func commit(_ id: String, by client: ClientContext) async {
        save()
        guard let automation = automations[id] else { return }
        version += 1
        await publish(automation, version, client)
        // An automation that has ended lets go of its radio and of what it started.
        if automation.state != .automationActive, Self.isRadio(automation.when) { await runtime?.disarm(id) }
    }

    /// Whether the `when` is on the radio rather than the clock.
    static func isRadio(_ when: Leyline_V1_AutomationTrigger) -> Bool {
        switch when.kind {
        case .carrier?, .record?, .job?: true
        case .schedule?, nil: false
        }
    }

    /// An action other than the wake, as the wake block names it.
    static func word(for action: Leyline_V1_AutomationAction) -> String? {
        switch action.kind {
        case .listen?: "listen"
        case .record?: "record"
        case .note(let note)?: "note in \(note.name)"
        case .notify(let notify)?:
            if case .webhook? = notify.target { "notify by webhook" } else { "notify on the Mac" }
        case .wake?, nil: nil
        }
    }

    private func save() {
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            var all = Leyline_V1_ListAutomationsResponse()
            all.automations = list()
            var data = try all.jsonUTF8Data()
            data.append(0x0a)
            try writePrivateFile(data, to: path)
        } catch {
            log.error("cannot write \(path): \(error)")
        }
    }

    /// Drops what ended more than `keptEndedNs` ago; true when it dropped any.
    @discardableResult
    private func dropOldEnded() -> Bool {
        let cutoff = timing.now() - Self.keptEndedNs
        let old = automations.filter { $0.value.state != .automationActive && $0.value.ended.atNs < cutoff && !$0.value.hasPendingWake }
        for id in old.keys { automations[id] = nil }
        return !old.isEmpty
    }

    /// Who the woken turn says wrote it. A schedule's wake carries nothing from the radio; AU-3's
    /// radio events will be RADIO_WAKE, which the worker treats as received text.
    static func origin(of when: Leyline_V1_AutomationTrigger) -> Leyline_V1_MessageOrigin {
        switch when.kind {
        case .schedule?, nil: return .scheduleWake
        default: return .radioWake
        }
    }

    private static func oldest(_ automation: Leyline_V1_Automation) -> Int64 {
        automation.pendingWake.events.first?.atNs ?? automation.lastFiredAtNs
    }

    /// Text put inside the wake block, which cannot close the block early.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "</wake", with: "</ wake").replacingOccurrences(of: "<wake", with: "< wake")
    }

    // MARK: Validation

    static func validate(_ when: Leyline_V1_AutomationTrigger, now: Int64, expires: Int64) throws {
        switch when.kind {
        case .schedule(let schedule)?:
            try validate(schedule, now: now, expires: expires)
        case .carrier(let carrier)?:
            try validate(carrier)
        case .record(let record)?:
            guard record.jobID.isEmpty || record.protocol.isEmpty else {
                throw EngineError.invalidArgument("a record when names a decode job or a protocol, not both", target: "when")
            }
        case .job(let job)?:
            guard job.jobID.isEmpty || job.kind.isEmpty else {
                throw EngineError.invalidArgument("a job when names a job or a kind of job, not both", target: "when")
            }
            guard job.kind.isEmpty || jobKinds.contains(job.kind) else {
                throw EngineError.invalidArgument("\(job.kind) is not a kind of job; the kinds are \(jobKinds.joined(separator: ", "))",
                                                  target: "when")
            }
            guard !job.states.contains(.unspecified) else {
                throw EngineError.invalidArgument("a job when's states are RUNNING, DEGRADED, COMPLETED, CANCELLED or FAILED", target: "when")
            }
        case nil:
            throw EngineError.invalidArgument("an automation needs a when: a schedule, a carrier, a record or a job", target: "when")
        }
    }

    static let jobKinds = ["scan", "decode", "record", "monitor"]

    static func validate(_ carrier: Leyline_V1_CarrierTrigger) throws {
        guard carrier.hasRange, carrier.range.maxHz > carrier.range.minHz else {
            throw EngineError.invalidArgument("a carrier when needs a frequency range with max above min", target: "when")
        }
        guard carrier.minSnrDb >= 0, carrier.minSnrDb.isFinite else {
            throw EngineError.invalidArgument("min_snr_db is a level in dB, 0 or more", target: "when")
        }
        for range in carrier.exclude where range.maxHz < range.minHz {
            throw EngineError.invalidArgument("an excluded range needs max at or above min", target: "when")
        }
        guard carrier.mode != .rawIq else {
            throw EngineError.invalidArgument("a carrier's mode is what listen and record demodulate; RAW_IQ is not one", target: "when")
        }
    }

    static func validate(_ schedule: Leyline_V1_Schedule, now: Int64, expires: Int64) throws {
        switch schedule.kind {
        case .onceAtNs(let at)?:
            guard at > now else { throw EngineError.invalidArgument("once_at_ns is in the past", target: "when") }
            guard at < expires else {
                throw EngineError.invalidArgument("once_at_ns is after the automation expires; give it lasts_ms up to 7 days",
                                                  target: "when")
            }
        case .everyMs(let ms)?:
            guard ms >= minEveryMs else {
                throw EngineError.invalidArgument("every_ms is at least \(minEveryMs) (a minute)", target: "when")
            }
            guard now + ms * 1_000_000 < expires else {
                throw EngineError.invalidArgument("every_ms is longer than the automation lasts, so it would never fire",
                                                  target: "when")
            }
        case .dailyAtMinute(let minute)?:
            guard minute < 1440 else {
                throw EngineError.invalidArgument("daily_at_minute is minutes after midnight, 0 to 1439", target: "when")
            }
        case nil:
            throw EngineError.invalidArgument("the schedule says neither once_at_ns, every_ms nor daily_at_minute", target: "when")
        }
    }

    static func validate(_ then: [Leyline_V1_AutomationAction], when: Leyline_V1_AutomationTrigger) throws {
        guard !then.isEmpty else { throw EngineError.invalidArgument("an automation needs something to do (then)", target: "then") }
        var seen: Set<String> = []
        for action in then {
            guard let word = word(for: action).map({ String($0.prefix { $0 != " " }) }) ?? (action.kind == nil ? nil : "wake") else {
                throw EngineError.invalidArgument("the daemon cannot carry out this action; it knows wake, listen, record, note and notify",
                                                  target: "then")
            }
            guard seen.insert(word).inserted else {
                throw EngineError.invalidArgument("an automation does each action once a firing; \(word) is there twice", target: "then")
            }
            switch action.kind {
            case .wake(let wake)?:
                guard wake.note.count <= maxNoteCharacters else {
                    throw EngineError.invalidArgument("a wake's note is longer than \(maxNoteCharacters) characters", target: "then")
                }
            case .listen?, .record?:
                guard case .carrier(let carrier)? = when.kind else {
                    throw EngineError.invalidArgument("\(word) acts on a carrier, so it needs a carrier when", target: "then")
                }
                guard carrier.edge != .down else {
                    throw EngineError.invalidArgument("\(word) acts on a carrier coming up; with edge DOWN there is nothing to \(word) to",
                                                      target: "then")
                }
            case .note(let note)?:
                _ = try NoteStore.validName(note.name)
                guard note.template.count <= AutomationRuntime.maxTemplateCharacters else {
                    throw EngineError.invalidArgument("a note's template is longer than \(AutomationRuntime.maxTemplateCharacters) characters",
                                                      target: "then")
                }
            case .notify(let notify)?:
                switch notify.target {
                case .webhook(let url)?:
                    guard let parsed = URL(string: url), parsed.scheme == "http" || parsed.scheme == "https", parsed.host != nil else {
                        throw EngineError.invalidArgument("a webhook is an http or https URL, not \(url)", target: "then")
                    }
                case .macosNotification(let on)?:
                    guard on else { throw EngineError.invalidArgument("notify says neither a webhook nor macos_notification", target: "then") }
                case nil:
                    throw EngineError.invalidArgument("notify says neither a webhook nor macos_notification", target: "then")
                }
            case nil:
                break
            }
        }
    }

    // MARK: Schedules

    /// When a new automation's schedule fires first.
    static func firstFire(of when: Leyline_V1_AutomationTrigger, after now: Int64, timeZone: TimeZone) -> Int64 {
        switch when.schedule.kind {
        case .onceAtNs(let at)?: return at
        case .everyMs(let ms)?: return now + ms * 1_000_000
        case .dailyAtMinute(let minute)?: return nextDaily(minute, after: now, timeZone: timeZone)
        case nil: return 0
        }
    }

    /// When a schedule that was due at `due` and fired at `now` fires next: never for once; for
    /// every N, the first multiple of N after `due` that is still ahead, so a daemon that was down
    /// fires once late rather than catching up; for daily, the next such minute after now.
    static func nextFire(of when: Leyline_V1_AutomationTrigger, due: Int64, now: Int64, timeZone: TimeZone) -> Int64 {
        switch when.schedule.kind {
        case .everyMs(let ms)?:
            let step = ms * 1_000_000
            let missed = max(0, (now - due) / step)
            return due + (missed + 1) * step
        case .dailyAtMinute(let minute)?:
            return nextDaily(minute, after: now, timeZone: timeZone)
        default:
            return 0
        }
    }

    static func nextDaily(_ minute: UInt32, after ns: Int64, timeZone: TimeZone) -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let after = Date(timeIntervalSince1970: Double(ns) / 1e9)
        let match = DateComponents(hour: Int(minute) / 60, minute: Int(minute) % 60, second: 0)
        guard let next = calendar.nextDate(after: after, matching: match, matchingPolicy: .nextTime) else { return 0 }
        return Int64((next.timeIntervalSince1970 * 1e9).rounded())
    }

    /// The `when` in words: "every 1 h", "daily at 08:00", "once at 2026-11-29 14:00".
    static func describe(_ when: Leyline_V1_AutomationTrigger, timeZone: TimeZone) -> String {
        switch when.kind {
        case .carrier(let c)?:
            let edge = switch c.edge {
            case .down: "down"
            case .both: "up or down"
            default: "up"
            }
            let snr = c.minSnrDb == 0 ? CarrierFold.Rules.defaultMinSNRDB : c.minSnrDb
            return "a carrier \(edge) in \(CapturePlanner.fmt(c.range.minHz)) to \(CapturePlanner.fmt(c.range.maxHz)) at \(String(format: "%.0f", snr)) dB or more"
        case .record(let r)?:
            let source = !r.jobID.isEmpty ? r.jobID : !r.protocol.isEmpty ? "the \(r.protocol) decoder" : "any decoder"
            return "a record from \(source)" + (r.predicate.all.isEmpty ? "" : " that matches")
        case .job(let j)?:
            let which = !j.jobID.isEmpty ? j.jobID : !j.kind.isEmpty ? "a \(j.kind) job" : "a job"
            return "\(which) ending"
        case .schedule?, nil:
            break
        }
        switch when.schedule.kind {
        case .onceAtNs(let at)?:
            return "once at \(clock(at, timeZone: timeZone))"
        case .everyMs(let ms)?:
            if ms % 3_600_000 == 0 { return "every \(ms / 3_600_000) h" }
            if ms % 60_000 == 0 { return "every \(ms / 60_000) min" }
            return "every \(Double(ms) / 1000) s"
        case .dailyAtMinute(let minute)?:
            return String(format: "daily at %02d:%02d", Int(minute) / 60, Int(minute) % 60)
        case nil:
            return "never"
        }
    }

    /// A time as the wake block and the log print it: local, to the second, with its offset.
    static func clock(_ ns: Int64, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xxx"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ns) / 1e9))
    }
}
