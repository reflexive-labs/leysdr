// SPDX-License-Identifier: GPL-3.0-or-later

// The notes: text files under `<data>/notes` that a client, the assistant above all, appends to
// and a person opens (jobs.proto, "Notes"; docs/plans/automation.md, AU-1).
//
// A note is one file named by whoever writes it first, and the store only ever adds to its end:
// nothing here truncates or replaces a file, so an append cannot lose what is already there. The
// folder is the store, as the recordings directory is: a note deleted in Finder is gone, and one
// dropped there with a valid name is listed. A note stops growing at `maxNoteBytes` and the folder
// at `maxNotes`; the person deletes one through `Resources.DeleteResource`, or in Finder.

import EngineCore
import Foundation
import LeylineProto
import Logging
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

actor NoteStore {
    /// The largest a note grows: an append that would take it past this is refused.
    static let maxNoteBytes: UInt64 = 1 << 20
    /// How many notes the folder holds: an append that would create one more is refused.
    static let maxNotes = 64
    /// The longest a name is before its extension.
    static let maxStemLength = 64
    static let extensions = ["md", "txt", "csv"]

    /// `<data>/notes`.
    private let directory: String
    private let log = Logger(label: "leyline.notes")

    init(directory: String) {
        self.directory = directory
    }

    /// `<data>/notes`, beside the conversations.
    static func directory(inData dataPath: String) -> String { dataPath + "/notes" }

    /// The `ley://` form of a note.
    static func uri(_ name: String) -> String { "ley://notes/" + name }

    /// The name a reference gives, a bare name or its `ley://notes/` uri, checked against the
    /// rules. INVALID_ARGUMENT, saying the rule, for anything else.
    static func validName(_ reference: String) throws -> String {
        let name = reference.hasPrefix("ley://notes/") ? String(reference.dropFirst("ley://notes/".count)) : reference
        guard let dot = name.lastIndex(of: "."), extensions.contains(String(name[name.index(after: dot)...])) else {
            throw EngineError.invalidArgument(
                "\(name.isEmpty ? "a note needs a name" : "\(name) is not a note name"); a note's name ends in .md, .txt or .csv, as gmrs-log.md",
                target: reference)
        }
        let stem = name[..<dot]
        let allowed = stem.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        guard !stem.isEmpty, stem.count <= maxStemLength, allowed, stem.first != "-" else {
            throw EngineError.invalidArgument(
                "\(name) is not a note name; a name is lower-case letters, digits and -, at most \(maxStemLength) before the extension, as gmrs-log.md",
                target: reference)
        }
        return name
    }

    // MARK: Writes

    /// Adds `text` to the end of the note, creating it first when it does not exist, and a newline
    /// after the text when it does not end in one. Returns the note as it stands after.
    func append(_ reference: String, text: String) throws -> Leyline_V1_Note {
        let name = try Self.validName(reference)
        guard !text.isEmpty else { throw EngineError.invalidArgument("there is nothing to append to \(name)", target: name) }
        var bytes = Data(text.utf8)
        if bytes.last != 0x0a { bytes.append(0x0a) }
        let path = self.path(name)
        let existing = size(at: path)
        if existing == nil {
            let count = names().count
            guard count < Self.maxNotes else {
                throw EngineError.failedPrecondition(
                    "the notes folder is full at \(Self.maxNotes) notes; delete one before starting \(name)", target: name)
            }
        }
        let after = (existing ?? 0) + UInt64(bytes.count)
        guard after <= Self.maxNoteBytes else {
            throw EngineError.failedPrecondition(
                "\(name) would grow past \(Self.maxNoteBytes / 1024) KiB, the most a note holds; start another note", target: name)
        }
        try ensureDirectory()
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw EngineError.internalError("cannot open \(path): \(String(cString: strerror(errno)))", target: name)
        }
        defer { close(fd) }
        let wrote = bytes.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard wrote else {
            throw EngineError.internalError("cannot write \(path): \(String(cString: strerror(errno)))", target: name)
        }
        if existing == nil { log.info("started the note \(name)") }
        guard let note = note(name) else {
            throw EngineError.internalError("\(path) is not there after the append", target: name)
        }
        return note
    }

    /// Removes the note and returns how many bytes it held. INVALID_ARGUMENT for one that does
    /// not exist.
    func delete(_ reference: String) throws -> UInt64 {
        let name = try Self.validName(reference)
        guard let size = size(at: path(name)) else { throw Self.missing(name) }
        do {
            try FileManager.default.removeItem(atPath: path(name))
        } catch {
            throw EngineError.internalError("cannot remove \(path(name)): \(error.localizedDescription)", target: name)
        }
        log.info("deleted the note \(name)")
        return size
    }

    // MARK: Reads

    /// Every note in the folder, newest change first. A file whose name breaks the rules is not a
    /// note and is left out.
    func list() -> [Leyline_V1_Note] {
        names().compactMap(note).sorted { $0.modifiedAtNs != $1.modifiedAtNs ? $0.modifiedAtNs > $1.modifiedAtNs : $0.name < $1.name }
    }

    /// The note, or INVALID_ARGUMENT when it does not exist.
    func get(_ reference: String) throws -> Leyline_V1_Note {
        let name = try Self.validName(reference)
        guard let note = note(name) else { throw Self.missing(name) }
        return note
    }

    /// The whole note.
    func read(_ reference: String) throws -> Leyline_V1_NoteText {
        let note = try get(reference)
        guard let data = FileManager.default.contents(atPath: path(note.name)) else { throw Self.missing(note.name) }
        var out = Leyline_V1_NoteText()
        out.note = note
        out.text = String(decoding: data, as: UTF8.self)
        return out
    }

    /// Where the note is on this machine. INVALID_ARGUMENT when it does not exist.
    func localPath(_ reference: String) throws -> String {
        path(try get(reference).name)
    }

    /// The notes as resources, for `ListResources`.
    func resources() -> [Leyline_V1_Resource] { list().map(Self.resource) }

    static func resource(_ note: Leyline_V1_Note) -> Leyline_V1_Resource {
        var r = Leyline_V1_Resource()
        r.uri = note.uri
        r.kind = .note
        r.createdAtNs = note.createdAtNs
        r.sizeBytes = note.sizeBytes
        r.metadata = ["name": note.name, "modified_at_ns": String(note.modifiedAtNs)]
        return r
    }

    // MARK: Internals

    private func path(_ name: String) -> String { directory + "/" + name }

    private func names() -> [String] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return all.filter { (try? Self.validName($0)) != nil }
    }

    private func size(at path: String) -> UInt64? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private func note(_ name: String) -> Leyline_V1_Note? {
        let path = self.path(name)
        guard let size = size(at: path), let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
        // Linux keeps no creation date; the last change stands in for it there.
        let created = (attributes[.creationDate] as? Date) ?? modified
        var note = Leyline_V1_Note()
        note.name = name
        note.uri = Self.uri(name)
        note.sizeBytes = size
        note.createdAtNs = Int64(created.timeIntervalSince1970 * 1e9)
        note.modifiedAtNs = Int64(modified.timeIntervalSince1970 * 1e9)
        return note
    }

    private func ensureDirectory() throws {
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw EngineError.internalError("cannot create \(directory): \(error.localizedDescription)", target: directory)
        }
    }

    private static func missing(_ name: String) -> EngineError {
        .invalidArgument("there is no note called \(name); ley notes lists them", target: name)
    }
}
