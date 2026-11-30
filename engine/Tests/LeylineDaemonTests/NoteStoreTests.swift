// SPDX-License-Identifier: GPL-3.0-or-later

// The notes (jobs.proto, "Notes"; docs/plans/automation.md, AU-1): the name rules, the two caps,
// an append that outlives the daemon, and the NOTE resource through Resources.

import EngineCore
import Foundation
import GRPCCore
@testable import LeylineServer
import LeylineProto
import XCTest

final class NoteStoreTests: XCTestCase {
    private func tempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "leyline-notes-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func refusal(_ body: () async throws -> Void) async -> EngineError? {
        do {
            try await body()
            return nil
        } catch let e as EngineError {
            return e
        } catch {
            XCTFail("not an EngineError: \(error)")
            return nil
        }
    }

    func testTheNameRules() throws {
        for good in ["gmrs-log.md", "a.txt", "2026-11-29.csv", "ley://notes/x1.md", String(repeating: "a", count: 64) + ".md"] {
            XCTAssertNoThrow(try NoteStore.validName(good), good)
        }
        XCTAssertEqual(try NoteStore.validName("ley://notes/gmrs-log.md"), "gmrs-log.md")
        for bad in ["", "log", "Log.md", "log.MD", "log.json", ".md", "-log.md", "log one.md", "../log.md", "a/b.md",
                    "log_1.md", "lög.md", String(repeating: "a", count: 65) + ".md", "ley://notes/"] {
            XCTAssertThrowsError(try NoteStore.validName(bad), bad) { error in
                XCTAssertEqual((error as? EngineError)?.code, EngineError.Code.invalidArgument, bad)
            }
        }
    }

    func testAnAppendCreatesTheNoteAndAddsALine() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = NoteStore(directory: dir + "/notes")
        let first = try await store.append("gmrs-log.md", text: "14:02 462.5625 MHz up")
        XCTAssertEqual(first.name, "gmrs-log.md")
        XCTAssertEqual(first.uri, "ley://notes/gmrs-log.md")
        XCTAssertEqual(first.sizeBytes, 22)
        _ = try await store.append("ley://notes/gmrs-log.md", text: "14:03 down\n")
        let read = try await store.read("gmrs-log.md")
        XCTAssertEqual(read.text, "14:02 462.5625 MHz up\n14:03 down\n", "a newline is added only when the text has none")
        XCTAssertEqual(read.note.sizeBytes, UInt64(read.text.utf8.count))

        let error = await refusal { _ = try await store.append("gmrs-log.md", text: "") }
        XCTAssertEqual(error?.code, EngineError.Code.invalidArgument)
        let missing = await refusal { _ = try await store.read("other.md") }
        XCTAssertEqual(missing?.code, EngineError.Code.invalidArgument)
        XCTAssertTrue(missing?.message.contains("no note called other.md") == true, missing?.message ?? "")
    }

    func testANoteStopsAtOneMebibyte() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = NoteStore(directory: dir + "/notes")
        let line = String(repeating: "x", count: 1023)  // 1 KiB with its newline
        for _ in 0..<1023 { _ = try await store.append("big.txt", text: line) }
        let full = try await store.append("big.txt", text: line)
        XCTAssertEqual(full.sizeBytes, NoteStore.maxNoteBytes, "an append that reaches the cap exactly is taken")
        let error = await refusal { _ = try await store.append("big.txt", text: "x") }
        XCTAssertEqual(error?.code, EngineError.Code.failedPrecondition)
        XCTAssertTrue(error?.message.contains("1024 KiB") == true, error?.message ?? "")
        let after = try await store.get("big.txt")
        XCTAssertEqual(after.sizeBytes, NoteStore.maxNoteBytes, "the refused append wrote nothing")
    }

    func testTheFolderStopsAtSixtyFourNotes() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = NoteStore(directory: dir + "/notes")
        for i in 0..<NoteStore.maxNotes { _ = try await store.append("n\(i).md", text: "one") }
        // A file that is not a note does not count, and the full folder still takes appends.
        try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "/notes/README"))
        _ = try await store.append("n0.md", text: "two")
        let error = await refusal { _ = try await store.append("one-more.md", text: "one") }
        XCTAssertEqual(error?.code, EngineError.Code.failedPrecondition)
        XCTAssertTrue(error?.message.contains("64 notes") == true, error?.message ?? "")
        _ = try await store.delete("n1.md")
        _ = try await store.append("one-more.md", text: "one")
        let count = await store.list().count
        XCTAssertEqual(count, NoteStore.maxNotes)
    }

    func testANoteOutlivesTheDaemon() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try await withDaemon(dir: dir) { c in
            var append = Leyline_V1_AppendNoteRequest()
            append.name = "night.md"
            append.text = "# The night"
            _ = try await c.notes.appendNote(append, metadata: testMetadata)
        }
        try await withDaemon(dir: dir) { c in
            var append = Leyline_V1_AppendNoteRequest()
            append.name = "night.md"
            append.text = "02:00 quiet"
            let note = try await c.notes.appendNote(append, metadata: testMetadata)
            XCTAssertEqual(note.uri, "ley://notes/night.md")
            var ref = Leyline_V1_NoteRef()
            ref.name = "night.md"
            let read = try await c.notes.readNote(ref, metadata: testMetadata)
            XCTAssertEqual(read.text, "# The night\n02:00 quiet\n")
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/data/notes/night.md"),
                          "the notes folder is <data>/notes")
        }
    }

    func testANoteIsAResource() async throws {
        try await withDaemon { c in
            var append = Leyline_V1_AppendNoteRequest()
            append.name = "gmrs-log.md"
            append.text = "one"
            _ = try await c.notes.appendNote(append, metadata: testMetadata)

            var list = Leyline_V1_ListResourcesRequest()
            list.kind = .note
            let listed = try await c.resources.listResources(list, metadata: testMetadata).resources
            XCTAssertEqual(listed.map(\.uri), ["ley://notes/gmrs-log.md"])
            XCTAssertEqual(listed.first?.kind, .note)
            XCTAssertEqual(listed.first?.sizeBytes, 4)
            XCTAssertEqual(listed.first?.metadata["name"], "gmrs-log.md")
            list.kind = .recording
            let recordings = try await c.resources.listResources(list, metadata: testMetadata).resources
            XCTAssertTrue(recordings.isEmpty)

            var ref = Leyline_V1_ResourceRef()
            ref.uri = "ley://notes/gmrs-log.md"
            let got = try await c.resources.getResource(ref, metadata: testMetadata)
            XCTAssertEqual(got.kind, .note)
            let path = try await c.resources.resolveLocalPath(ref, metadata: testMetadata).path
            XCTAssertEqual(path, c.dataPath + "/notes/gmrs-log.md")
            let deleted = try await c.resources.deleteResource(ref, metadata: testMetadata)
            XCTAssertEqual(deleted.uri, "ley://notes/gmrs-log.md")
            XCTAssertEqual(deleted.freedBytes, 4)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
            do {
                _ = try await c.resources.getResource(ref, metadata: testMetadata)
                XCTFail("a deleted note is still a resource")
            } catch let e as RPCError {
                XCTAssertEqual(e.code, .invalidArgument)
            }
        }
    }
}
