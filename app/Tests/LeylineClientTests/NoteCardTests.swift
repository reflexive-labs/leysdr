// SPDX-License-Identifier: Apache-2.0

import Foundation
import LeylineProto
import XCTest

@testable import LeylineClient

/// A note on an assistant's step: which steps carry a card, the name and URI it reads, and why
/// its buttons are disabled.
final class NoteCardTests: XCTestCase {
    func step(
        _ tool: String = "write_note", args: String = #"{"name":"gmrs-log.md","text":"hi"}"#,
        result: String = #"{"name":"gmrs-log.md","uri":"ley://notes/gmrs-log.md","bytes":3}"#,
        state: Leyline_V1_ToolCallState = .toolCallDone, isError: Bool = false
    ) -> StepRow {
        var c = Leyline_V1_ToolCall()
        c.callID = "c1"
        c.tool = tool
        c.argumentsJson = args
        c.resultJson = result
        c.state = state
        c.isError = isError
        return StepRow(c)
    }

    func testAWriteOrAReadThatWorkedCarriesTheNote() {
        let card = NoteCard.card(for: step())
        XCTAssertEqual(card, NoteCard(name: "gmrs-log.md", uri: "ley://notes/gmrs-log.md"))
        XCTAssertEqual(
            NoteCard.card(for: step("read_note", args: #"{"name":"gmrs-log.md"}"#))?.name,
            "gmrs-log.md")
    }

    func testTheResultNamesTheNoteElseTheArguments() {
        XCTAssertEqual(
            NoteCard.card(for: step(result: ""))?.uri, "ley://notes/gmrs-log.md",
            "a result that is not JSON: the call's name")
        XCTAssertEqual(
            NoteCard.card(
                for: step(args: #"{"name":"asked.md"}"#, result: #"{"name":"kept.md"}"#))?.name,
            "kept.md", "the daemon's name wins")
        XCTAssertEqual(
            NoteCard.card(for: step(result: #"{"name":"a.md","uri":"https://example.com"}"#))?
                .uri,
            "ley://notes/a.md", "a URI that is not a note's is not opened")
        XCTAssertNil(NoteCard.card(for: step(args: "{}", result: "{}")), "no name at all")
        XCTAssertNil(NoteCard.card(for: step(args: #"{"name":"  "}"#, result: "")))
    }

    func testOtherStepsAndUnfinishedOrFailedOnesCarryNone() {
        XCTAssertNil(NoteCard.card(for: step("tune")))
        XCTAssertNil(NoteCard.card(for: step(state: .toolCallRunning)))
        XCTAssertNil(NoteCard.card(for: step(state: .toolCallAwaitingApproval)))
        XCTAssertNil(NoteCard.card(for: step(state: .toolCallRefused)))
        XCTAssertNil(NoteCard.card(for: step(isError: true)), "the note is full, say")
    }

    func testTheButtonsSayWhyTheyAreDisabled() {
        XCTAssertEqual(
            NoteCard.unavailableWords(code: "INVALID_ARGUMENT", message: "no note a.md"),
            "The note is gone: it was deleted.")
        XCTAssertEqual(
            NoteCard.unavailableWords(code: "UNAVAILABLE", message: ""),
            "The engine is not running, so the note cannot be found.")
        XCTAssertEqual(
            NoteCard.unavailableWords(code: "INTERNAL", message: "disk on fire"), "disk on fire")
        XCTAssertEqual(
            NoteCard.unavailableWords(code: "INTERNAL", message: ""),
            "The note cannot be found (INTERNAL).")
    }
}
