// SPDX-License-Identifier: GPL-3.0-or-later

// leyline.v1.Automations (automation.proto). `AutomationStore` keeps them and carries them out;
// this file maps the RPCs onto it. Every reply is the automation's whole state after the call, the
// same state `Event.automation` carries.

import EngineCore
import Foundation
import GRPCCore
import LeylineProto

struct AutomationsService: Leyline_V1_Automations.SimpleServiceProtocol {
    let automations: AutomationStore
    let store: SessionStore

    func createAutomation(request: Leyline_V1_CreateAutomationRequest, context _: ServerContext) async throws -> Leyline_V1_Automation {
        let client = ClientContext.current
        await store.touchUnary(client)
        return try await mapErrors { try await automations.create(request, by: client) }
    }

    func listAutomations(request _: Leyline_V1_ListAutomationsRequest, context _: ServerContext) async throws
        -> Leyline_V1_ListAutomationsResponse
    {
        await store.touchUnary(ClientContext.current)
        var out = Leyline_V1_ListAutomationsResponse()
        out.automations = await automations.list()
        return out
    }

    func getAutomation(request: Leyline_V1_AutomationRef, context _: ServerContext) async throws -> Leyline_V1_Automation {
        await store.touchUnary(ClientContext.current)
        return try await mapErrors { try await automations.get(request.automationID) }
    }

    func cancelAutomation(request: Leyline_V1_AutomationRef, context _: ServerContext) async throws -> Leyline_V1_Automation {
        let client = ClientContext.current
        await store.touchUnary(client)
        return try await mapErrors { try await automations.cancel(request.automationID, by: client) }
    }
}
