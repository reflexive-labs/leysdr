// SPDX-License-Identifier: Apache-2.0

// A note on an assistant's step (docs/plans/automation.md, AU-1): when the assistant wrote to a
// note or read one, the panel shows a card on that step with the note's name and two buttons,
// Open (the file in its default app) and Show in Finder, rather than a link in its prose. A note is
// `ley://notes/<name>`, a file in the daemon's notes folder that `ResolveLocalPath` finds; the
// panel does not render it.

import Foundation

/// Why a note card's buttons are disabled, in words for their tooltip.
public struct NoteUnavailable: Error, Sendable, Equatable {
    public let words: String
    public init(_ words: String) { self.words = words }
}

/// The card a `write_note` or `read_note` step carries.
public struct NoteCard: Sendable, Equatable {
    /// The note's name with its extension: `gmrs-log.md`.
    public let name: String
    /// `ley://notes/<name>`, which `ResolveLocalPath` turns into the file.
    public let uri: String

    public static let writeTool = "write_note"
    public static let readTool = "read_note"

    public init(name: String, uri: String? = nil) {
        self.name = name
        self.uri = uri ?? Self.uri(of: name)
    }

    public static func uri(of name: String) -> String { "ley://notes/\(name)" }

    /// The card for a step: a `write_note` or `read_note` call that is done and did not fail,
    /// named by its result's `name` (the tool's contract), else by its arguments' `name`. Nil for
    /// any other step, and for one that names no note.
    public static func card(for step: StepRow) -> NoteCard? {
        guard step.tool == writeTool || step.tool == readTool,
            step.state == .toolCallDone, !step.isError
        else { return nil }
        let result = AssistantWords.jsonObject(step.resultJSON)
        let args = AssistantWords.jsonObject(step.argumentsJSON)
        guard let name = text(result?["name"]) ?? text(args?["name"]) else { return nil }
        let uri = text(result?["uri"]).flatMap { $0.hasPrefix("ley://notes/") ? $0 : nil }
        return NoteCard(name: name, uri: uri)
    }

    private static func text(_ v: JSONValue?) -> String? {
        guard case .string(let s)? = v else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Why Open and Show in Finder are disabled, for their tooltip, from the error
    /// `ResolveLocalPath` gave.
    public static func unavailableWords(code: String, message: String) -> String {
        switch code {
        case "INVALID_ARGUMENT":
            // The daemon's answer for a name it has no note by (NoteStore).
            return "The note is gone: it was deleted."
        case "UNAVAILABLE":
            return "The engine is not running, so the note cannot be found."
        default:
            return message.isEmpty ? "The note cannot be found (\(code))." : message
        }
    }

    /// The file `ResolveLocalPath` named is not on this Mac: a daemon on another machine answers
    /// with a path of its own.
    public static let missingWords =
        "The note's file is not on this Mac: it was deleted, or the engine runs on another one."
}
