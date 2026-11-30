// SPDX-License-Identifier: GPL-3.0-or-later

// leyline.v1.Notes: append to a note and read one back (jobs.proto, "Notes"). `NoteStore` holds
// the files; listing, the path and deleting go through `Resources`, as every other store's do.

import EngineCore
import Foundation
import GRPCCore
import LeylineProto

struct NotesService: Leyline_V1_Notes.SimpleServiceProtocol {
    let notes: NoteStore
    let store: SessionStore

    func appendNote(request: Leyline_V1_AppendNoteRequest, context _: ServerContext) async throws -> Leyline_V1_Note {
        await store.touchUnary(ClientContext.current)
        return try await mapErrors { try await notes.append(request.name, text: request.text) }
    }

    func readNote(request: Leyline_V1_NoteRef, context _: ServerContext) async throws -> Leyline_V1_NoteText {
        await store.touchUnary(ClientContext.current)
        return try await mapErrors { try await notes.read(request.name) }
    }
}
