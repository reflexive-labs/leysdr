// SPDX-License-Identifier: GPL-3.0-or-later

// A wake: a turn the daemon starts in a conversation for an automation (automation.proto,
// `WakeAction`; docs/plans/automation.md, AU-2). It goes through `send` like a message, as the
// daemon, with the user turn and the `UserMessage` marked with the wake's origin and automation,
// and `no_view_tools` set: the app may be closed, and a view call nobody answers would wait for
// ever. Only an IDLE conversation takes one; the automation store keeps a wake that finds the
// conversation busy and offers it again when it is idle.

import EngineCore
import Foundation
import LeylineProto

extension ConversationStore {
    /// How a wake marks what `send` writes.
    struct WakeMark: Sendable {
        var origin: Leyline_V1_MessageOrigin
        var automationID: String

        func mark(_ message: inout Leyline_V1_UserMessage) {
            message.origin = origin
            message.automationID = automationID
            message.noViewTools = true
        }

        func mark(_ turn: inout Leyline_V1_Turn) {
            turn.origin = origin
            turn.automationID = automationID
        }
    }

    /// Starts a woken turn, or says why it cannot: busy when the conversation is on a turn or
    /// waiting on a question, gone when it has ended or is not kept, failed when the turn could
    /// not begin (no key, a worker that would not start).
    func wake(_ request: AutomationStore.WakeRequest) async -> AutomationStore.WakeOutcome {
        let id = request.conversationID
        guard let conversation = try? get(id) else { return .gone("its conversation \(id) is not kept any more") }
        if let outcome = Self.wakeOutcome(blockedBy: conversation.state) { return outcome }
        // A message accepted a moment ago reads IDLE until its worker has started.
        if accepting.contains(id) { return .busy("the conversation is on a turn") }
        do {
            _ = try await send(id, text: request.text, by: .daemon,
                               wake: WakeMark(origin: request.origin, automationID: request.automationID))
            return .delivered
        } catch let error as EngineError {
            // Starting a worker suspends, and the conversation may have moved on meanwhile.
            if let now = try? get(id), let outcome = Self.wakeOutcome(blockedBy: now.state) { return outcome }
            if accepting.contains(id) { return .busy("the conversation is on a turn") }
            return .failed(error)
        } catch {
            return .failed(.internalError("\(error)", target: id))
        }
    }

    /// Why a conversation in `state` cannot take a wake now; nil when it is IDLE.
    static func wakeOutcome(blockedBy state: Leyline_V1_ConversationState) -> AutomationStore.WakeOutcome? {
        switch state {
        case .conversationIdle: nil
        case .conversationWaiting: .busy("the conversation is waiting for an answer to a question")
        case .conversationEnded: .gone("its conversation was ended")
        case .conversationFailed: .gone("its conversation failed")
        default: .busy("the conversation is on a turn")
        }
    }
}
