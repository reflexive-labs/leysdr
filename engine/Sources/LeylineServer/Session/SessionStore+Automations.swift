// SPDX-License-Identifier: GPL-3.0-or-later

// The automations on the event plane (automation.proto). `AutomationStore` owns them; the store
// publishes each whole every time it changes, an ended one included (invariant 6).

import EngineCore
import Foundation
import LeylineProto

extension SessionStore {
    /// Installed by the daemon so `GetState` carries the automations.
    func setAutomationsProvider(_ provider: @escaping @Sendable () async -> [Leyline_V1_Automation]) {
        automationsProvider = provider
    }

    /// Publishes one automation, unless a newer state of it is already out: the automation store's
    /// changes cross an actor hop to get here, as a conversation's do (`publishConversation`).
    func publishAutomation(_ automation: Leyline_V1_Automation, version: UInt64, by: ClientContext) {
        let id = automation.automationID
        guard version > automationPublishedVersions[id, default: 0] else { return }
        automationPublishedVersions[id] = version
        emit(.automation(automation), captureID: nil, by: by)
    }
}
