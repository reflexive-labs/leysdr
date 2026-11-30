// SPDX-License-Identifier: Apache-2.0

// The command file a check run drives the app through (docs/dev/app.md, "The command file";
// docs/plans/mac-loop.md, "The protocol"). `LEYLINE_APP_CONTROL` names a directory: the app
// writes `ready.json` there once it is live, reads one JSON command per line from
// `commands.jsonl`, and answers each in `out/<id>.json`. A file the app watches, rather than a
// socket, keeps one protocol to the daemon (invariant 1) and needs no port or socket permission.
// The shapes are plain data, kept here so the Linux tests hold the keys `go/cmd/leyshots` reads
// and writes; the app runs the commands.

import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The command file's names, and whether this run is staged at all.
public enum AppControl {
    /// The variable naming the control directory. With it unset no command is read.
    public static let environmentKey = "LEYLINE_APP_CONTROL"
    /// The app reads new lines this often; the client's appends are seen within this long.
    public static let pollMilliseconds = 100
    public static let readyName = "ready.json"
    public static let commandsName = "commands.jsonl"
    public static let outName = "out"

    /// The control directory from the environment, or nil when the run takes no commands.
    public static func directory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let d = environment[environmentKey], !d.isEmpty else { return nil }
        return d
    }

    /// Whether this is a staged run: a stage file, a control directory, or both. A staged run
    /// writes nothing to UserDefaults and draws deterministic frames.
    public static func isStaged(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        ShotStage.path(environment: environment) != nil
            || directory(environment: environment) != nil
    }

    /// The variable naming the clock a staged run's daemon started at (`leylined --wall-clock`).
    public static let wallClockKey = "LEYLINE_APP_WALL_CLOCK"

    /// Seconds to add to the Mac's clock to read the daemon's dates as it does, in a staged run
    /// whose daemon starts at a scene's `clock` (`HH:MM`, today): its automations' next and
    /// ended times are on that clock. Zero when the variable is unset or not `HH:MM`.
    public static func wallClockOffset(
        environment: [String: String] = ProcessInfo.processInfo.environment, now: Date = Date(),
        calendar: Calendar = .current
    ) -> TimeInterval {
        guard let s = environment[wallClockKey] else { return 0 }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 }),
            let hour = Int(parts[0]), let minute = Int(parts[1]),
            (0...23).contains(hour), (0...59).contains(minute),
            let at = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now)
        else { return 0 }
        return at.timeIntervalSince(now)
    }

    /// Writes a temp file beside `url`, then rename(2), so a reader waiting for the file never
    /// sees half of it (`docs/dev/swift-style.md`, "Foundation on two platforms").
    public static func writeReplacing(_ data: Data, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data.write(to: tmp, options: .atomic)
        guard rename(tmp.path, url.path) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    /// JSON with sorted keys, so two runs of one state give the same bytes, and paths with
    /// their slashes as they are.
    public static func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

/// The window's accessibility identifiers, which the command file's `press` names and `ax`
/// prints (docs/dev/app.md, "Staged runs", has the scheme): lowercase words joined by dots, the
/// area first. A list's rows end in their data, slugged here so a name with spaces or capitals
/// still makes one word of the identifier.
public enum ViewIdentifier {
    /// `Club repeater` → `club-repeater`: lowercase ASCII letters and digits, every other run of
    /// characters one hyphen, none at either end. A name with no letter or digit is `_`.
    public static func slug(_ s: String) -> String {
        var out = ""
        var gap = false
        for ch in s.lowercased().unicodeScalars {
            if ("a"..."z").contains(ch) || ("0"..."9").contains(ch) {
                if gap, !out.isEmpty { out.append("-") }
                out.unicodeScalars.append(ch)
                gap = false
            } else {
                gap = true
            }
        }
        return out.isEmpty ? "_" : out
    }

    /// A sweep hit's slug, unique among `hits`: its label's, and when another hit has the same
    /// label (two hits on one plan channel, two plans naming a channel `WX`), `-2`, `-3` on
    /// the second and later of them by frequency. The first keeps the plain slug, so a sweep with
    /// no repeated label names its hits as it always has; the count is used rather than the
    /// frequency because the frequency a sweep measures moves from run to run.
    public static func hitSlug(_ hit: SweepHit, among hits: [SweepHit]) -> String {
        let base = slug(hit.label)
        let before = hits.filter { $0.hz < hit.hz && slug($0.label) == base }.count
        return before == 0 ? base : "\(base)-\(before + 1)"
    }
}

/// `ready.json`: written once the session is live and has its first channel, or when the waits
/// for those run out (`ok` false then, with the reason in `error`).
public struct ControlReady: Sendable, Equatable, Codable {
    public var ok: Bool
    public var pid: Int
    public var windowNumber: Int
    /// The window's backing scale: pixels per point in every picture the run takes.
    public var scale: Double
    public var error: String

    enum CodingKeys: String, CodingKey {
        case ok, pid, scale, error
        case windowNumber = "window_number"
    }

    public init(ok: Bool, pid: Int, windowNumber: Int, scale: Double, error: String = "") {
        self.ok = ok
        self.pid = pid
        self.windowNumber = windowNumber
        self.scale = scale
        self.error = error
    }
}

/// One line of `commands.jsonl`, checked: every field the command needs is present and usable.
public struct ControlCommand: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// A `ShotStage` applied to the running window; its `settle` is slept and its `window`
        /// resizes.
        case stage(ShotStage)
        /// The picture of the main window, or of Settings, after `settle` seconds.
        case snapshot(settle: Double, window: TreeWindow)
        case state
        /// The tree of one of the app's windows.
        case ax(window: TreeWindow)
        case key(KeyChord)
        case type(String)
        case press(identifier: String)
        /// An adjustable element's increment (`up`) or decrement, as VoiceOver's are.
        case adjust(identifier: String, up: Bool)
        /// Chooses an item of a pop-up or segmented control by its title.
        case pick(identifier: String, item: String)
        /// Rests the pointer on an element or a point; `state.tooltip` then says what shows.
        case hover(PointTarget)
        /// A mouse click there, left or right, for what `press` cannot reach.
        case click(PointTarget, right: Bool)
        /// The left button pressed there, moved `dx` and `dy` points in steps, and released: a
        /// drag, for the band rail's thumb and anything else a press that moves reaches.
        case drag(PointTarget, dx: Double, dy: Double)
        /// A trackpad's two-finger scroll over the scroll view there, `dy` points toward the
        /// bottom of its content (negative toward the top), in steps with the gesture's phases.
        case scroll(PointTarget, dy: Double)
        /// A menu bar item by its titles (`View>Show Assistant`): pressed, or with `read` only
        /// described.
        case menu(path: String, read: Bool)
        case wait(seconds: Double)
        case quit
    }

    /// Where a `hover`, a `click`, a `drag` or a `scroll` goes: the centre of the element with an identifier, or a
    /// point in points from the window's top-left corner, toolbar included, as the regions and
    /// the `ax` frames are measured.
    public enum PointTarget: Sendable, Equatable {
        case identifier(String)
        case point(x: Double, y: Double)
    }

    /// The window an `ax` reads: the main window, popovers and sheets included, by default; the
    /// Settings window, while it is open; or the open popover or sheet alone (a sheet over the
    /// main window, else over Settings).
    public enum TreeWindow: String, Sendable, Equatable, CaseIterable {
        case main, settings, popover, sheet
    }

    public var id: Int
    public var action: Action

    public init(id: Int, action: Action) {
        self.id = id
        self.action = action
    }

    /// A line as it parsed: a command to run, or the reason it cannot run. A refusal with an
    /// id is answered `ok:false`; one without has nowhere to be answered and is only logged.
    public enum Parsed: Sendable, Equatable {
        case command(ControlCommand)
        case refused(id: Int?, reason: String)
    }

    private struct Line: Decodable {
        var id: Int?
        var cmd: String?
        var stage: ShotStage?
        var settle: Double?
        var keys: String?
        var text: String?
        var identifier: String?
        var seconds: Double?
        var window: String?
        var x: Double?
        var y: Double?
        var button: String?
        var menu: String?
        var read: Bool?
        var dx: Double?
        var dy: Double?
    }

    private struct LineID: Decodable {
        var id: Int?
    }

    public static func parse(_ line: Data) -> Parsed {
        let fields: Line
        do {
            fields = try JSONDecoder().decode(Line.self, from: line)
        } catch {
            // A line whose other fields do not decode may still carry its id, so the client
            // hears why rather than waiting out its timeout.
            let id = (try? JSONDecoder().decode(LineID.self, from: line))?.id
            return .refused(id: id, reason: "the line is not a command: \(error)")
        }
        guard let id = fields.id else { return .refused(id: nil, reason: "the command has no id") }
        guard let cmd = fields.cmd, !cmd.isEmpty else {
            return .refused(id: id, reason: "the command has no cmd")
        }
        switch action(cmd, fields) {
        case .success(let a): return .command(ControlCommand(id: id, action: a))
        case .failure(let why): return .refused(id: id, reason: why.reason)
        }
    }

    private struct Refusal: Error {
        let reason: String
    }

    private static func action(_ cmd: String, _ line: Line) -> Result<Action, Refusal> {
        switch cmd {
        case "stage":
            guard let stage = line.stage else {
                return .failure(Refusal(reason: "stage needs a stage"))
            }
            do {
                try stage.validate()
            } catch {
                return .failure(Refusal(reason: "\(error)"))
            }
            return .success(.stage(stage))
        case "snapshot":
            let settle = line.settle ?? 0
            guard settle.isFinite, settle >= 0 else {
                return .failure(Refusal(reason: "settle must be zero or more seconds"))
            }
            let window = TreeWindow(rawValue: line.window ?? TreeWindow.main.rawValue)
            guard let window, window == .main || window == .settings else {
                return .failure(Refusal(reason: "a snapshot's window must be main or settings"))
            }
            return .success(.snapshot(settle: settle, window: window))
        case "state": return .success(.state)
        case "ax":
            guard let window = TreeWindow(rawValue: line.window ?? TreeWindow.main.rawValue) else {
                return .failure(Refusal(reason: "window must be main, settings, popover or sheet"))
            }
            return .success(.ax(window: window))
        case "key":
            guard let keys = line.keys else { return .failure(Refusal(reason: "key needs keys")) }
            guard let chord = KeyChord(keys) else {
                return .failure(Refusal(reason: "keys \(keys) is not a key the app can send"))
            }
            return .success(.key(chord))
        case "type":
            guard let text = line.text, !text.isEmpty else {
                return .failure(Refusal(reason: "type needs text"))
            }
            return .success(.type(text))
        case "press":
            guard let identifier = line.identifier, !identifier.isEmpty else {
                return .failure(Refusal(reason: "press needs an identifier"))
            }
            return .success(.press(identifier: identifier))
        case "increment", "decrement":
            guard let identifier = line.identifier, !identifier.isEmpty else {
                return .failure(Refusal(reason: "\(cmd) needs an identifier"))
            }
            return .success(.adjust(identifier: identifier, up: cmd == "increment"))
        case "pick":
            guard let identifier = line.identifier, !identifier.isEmpty, let item = line.text,
                !item.isEmpty
            else {
                return .failure(Refusal(reason: "pick needs an identifier and the item's text"))
            }
            return .success(.pick(identifier: identifier, item: item))
        case "hover", "click", "drag", "scroll":
            let target: PointTarget
            switch (line.identifier, line.x, line.y) {
            case (let id?, nil, nil) where !id.isEmpty: target = .identifier(id)
            case (nil, let x?, let y?) where x.isFinite && y.isFinite: target = .point(x: x, y: y)
            default:
                return .failure(Refusal(reason: "\(cmd) needs an identifier, or x and y"))
            }
            if cmd == "drag" {
                let dx = line.dx ?? 0
                let dy = line.dy ?? 0
                guard line.button == nil, dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else {
                    return .failure(
                        Refusal(reason: "drag needs dx or dy, a distance in points, and no button"))
                }
                return .success(.drag(target, dx: dx, dy: dy))
            }
            if cmd == "scroll" {
                guard let dy = line.dy, dy.isFinite, dy != 0, line.dx == nil, line.button == nil
                else {
                    return .failure(
                        Refusal(
                            reason: "scroll needs dy, a distance in points, and no dx or button"))
                }
                return .success(.scroll(target, dy: dy))
            }
            guard line.dx == nil, line.dy == nil else {
                return .failure(Refusal(reason: "\(cmd) takes no dx or dy"))
            }
            if cmd == "hover" {
                guard line.button == nil else {
                    return .failure(Refusal(reason: "hover takes no button"))
                }
                return .success(.hover(target))
            }
            switch line.button ?? "left" {
            case "left": return .success(.click(target, right: false))
            case "right": return .success(.click(target, right: true))
            default: return .failure(Refusal(reason: "a click's button must be left or right"))
            }
        case "menu":
            guard let path = line.menu, !path.isEmpty,
                !path.split(separator: ">", omittingEmptySubsequences: false).contains("")
            else {
                return .failure(Refusal(reason: "menu needs titles joined by >"))
            }
            return .success(.menu(path: path, read: line.read ?? false))
        case "wait":
            guard let s = line.seconds, s.isFinite, s >= 0 else {
                return .failure(Refusal(reason: "wait needs seconds, zero or more"))
            }
            return .success(.wait(seconds: s))
        case "quit": return .success(.quit)
        default:
            return .failure(Refusal(reason: "unknown cmd \(cmd)"))
        }
    }
}

/// `out/<id>.json`: whether the command ran, why not, the files it wrote (relative to the
/// control directory) and its result, `{}` when it has none.
public struct ControlAnswer: Sendable, Equatable, Codable {
    public var id: Int
    public var ok: Bool
    public var error: String
    public var files: [String]
    public var result: JSONValue

    public init(
        id: Int, ok: Bool, error: String = "", files: [String] = [],
        result: JSONValue = .object([:])
    ) {
        self.id = id
        self.ok = ok
        self.error = error
        self.files = files
        self.result = result
    }

    /// The answer file's path relative to the control directory.
    public static func path(id: Int) -> String { "\(AppControl.outName)/\(id).json" }

    /// A result value from any encodable shape, through its JSON.
    public static func result<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: AppControl.encoded(value))
    }
}

/// `snapshot`'s result: the picture's scale and point size, and the regions as `regions.json`
/// gives them.
public struct ControlSnapshot: Sendable, Equatable, Encodable {
    public var scale: Double
    public var widthPt: Double
    public var heightPt: Double
    public var regions: [ShotRegion: ShotRegions.Rect]

    enum CodingKeys: String, CodingKey {
        case scale, regions
        case widthPt = "width_pt"
        case heightPt = "height_pt"
    }

    public init(
        scale: Double, widthPt: Double, heightPt: Double, regions: [ShotRegion: ShotRegions.Rect]
    ) {
        self.scale = scale
        self.widthPt = widthPt
        self.heightPt = heightPt
        self.regions = regions
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scale, forKey: .scale)
        try c.encode(widthPt, forKey: .widthPt)
        try c.encode(heightPt, forKey: .heightPt)
        try c.encode(
            Dictionary(uniqueKeysWithValues: regions.map { ($0.key.rawValue, $0.value) }),
            forKey: .regions)
    }
}

/// `state.window`: the main window's frame in points, toolbar included, and the least the person
/// can make it.
public struct ControlWindowSize: Sendable, Equatable, Codable {
    public var width: Double
    public var height: Double
    public var minWidth: Double
    public var minHeight: Double

    enum CodingKeys: String, CodingKey {
        case width, height
        case minWidth = "min_width"
        case minHeight = "min_height"
    }

    public init(width: Double, height: Double, minWidth: Double, minHeight: Double) {
        self.width = width
        self.height = height
        self.minWidth = minWidth
        self.minHeight = minHeight
    }
}

/// `state.alert`: the sheet over a window (an alert, a confirmation): its title, its message
/// when it has one, and its buttons' titles in order.
public struct ControlAlert: Sendable, Equatable, Codable {
    public var title: String
    public var message: String?
    public var buttons: [String]

    public init(title: String, message: String? = nil, buttons: [String]) {
        self.title = title
        self.message = message
        self.buttons = buttons
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(message, forKey: .message)
        try c.encode(buttons, forKey: .buttons)
    }
}

/// `state.view`: the frequencies at the spectrum and waterfall's two edges and the width between
/// them, the part of them the band rail's thumb covers, and the spectrum's edge marker.
public struct ControlView: Sendable, Equatable, Codable {
    public var loHz: UInt64
    public var hiHz: UInt64
    public var spanHz: UInt64
    /// The thumb's ends on the rail, nil when the rail does not show the view.
    public var thumbLoHz: UInt64?
    public var thumbHiHz: UInt64?
    /// The edge marker's words as drawn (`146.940 ▸`), nil while the view shows the tuned
    /// channel.
    public var edge: String?

    enum CodingKeys: String, CodingKey {
        case edge
        case loHz = "lo_hz"
        case hiHz = "hi_hz"
        case spanHz = "span_hz"
        case thumbLoHz = "thumb_lo_hz"
        case thumbHiHz = "thumb_hi_hz"
    }

    public init(
        loHz: UInt64, hiHz: UInt64, thumbLoHz: UInt64? = nil, thumbHiHz: UInt64? = nil,
        edge: String? = nil
    ) {
        self.loHz = loHz
        self.hiHz = hiHz
        self.spanHz = hiHz >= loHz ? hiHz - loHz : 0
        self.thumbLoHz = thumbLoHz
        self.thumbHiHz = thumbHiHz
        self.edge = edge
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(loHz, forKey: .loHz)
        try c.encode(hiHz, forKey: .hiHz)
        try c.encode(spanHz, forKey: .spanHz)
        try c.encode(thumbLoHz, forKey: .thumbLoHz)
        try c.encode(thumbHiHz, forKey: .thumbHiHz)
        try c.encode(edge, forKey: .edge)
    }
}

/// `state.capture`: the frequencies the radio captures.
public struct ControlSpan: Sendable, Equatable, Codable {
    public var loHz: UInt64
    public var hiHz: UInt64

    enum CodingKeys: String, CodingKey {
        case loHz = "lo_hz"
        case hiHz = "hi_hz"
    }

    public init(loHz: UInt64, hiHz: UInt64) {
        self.loHz = loHz
        self.hiHz = hiHz
    }
}

/// `state.transport`: the transport bar's words as it draws them, read from its accessibility
/// elements, so a narrow bar's dropped words read as gone.
public struct ControlTransport: Sendable, Equatable, Codable {
    /// The tuning field's digits without the unit: `146.9401`, or what is being typed.
    public var tuning: String?
    /// The words over the squelch track: `open · 33 dB above the marker`, or in a narrow bar
    /// `open · 33 dB`.
    public var squelchCaption: String?
    /// True when the caption is the short one, nil without a caption.
    public var squelchCaptionShort: Bool?
    /// The three words under the track, left to right and joined by ` · `
    /// (`muted below · marker -53 dBFS · heard above`); empty when the bar is too narrow for
    /// them. One string, so a check's `expect` can say they are gone.
    public var squelchWords: String

    enum CodingKeys: String, CodingKey {
        case tuning
        case squelchCaption = "squelch_caption"
        case squelchCaptionShort = "squelch_caption_short"
        case squelchWords = "squelch_words"
    }

    public init(
        tuning: String? = nil, squelchCaption: String? = nil, squelchCaptionShort: Bool? = nil,
        squelchWords: String = ""
    ) {
        self.tuning = tuning
        self.squelchCaption = squelchCaption
        self.squelchCaptionShort = squelchCaptionShort
        self.squelchWords = squelchWords
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tuning, forKey: .tuning)
        try c.encode(squelchCaption, forKey: .squelchCaption)
        try c.encode(squelchCaptionShort, forKey: .squelchCaptionShort)
        try c.encode(squelchWords, forKey: .squelchWords)
    }
}

/// `state.assistant`: the assistant's panel while it is shown.
public struct ControlAssistant: Sendable, Equatable, Codable {
    /// One turn of the conversation, oldest first: `user` or `assistant`, its text, and whether
    /// the panel says `Stopped.` under it.
    public struct Turn: Sendable, Equatable, Codable {
        public var role: String
        public var text: String
        public var stopped: Bool

        public init(role: String, text: String, stopped: Bool = false) {
            self.role = role
            self.text = text
            self.stopped = stopped
        }
    }

    /// A button the panel shows (New, Stop, Decline, Allow…), by its identifier.
    public struct Button: Sendable, Equatable, Codable {
        public var id: String
        public var title: String
        public var enabled: Bool

        public init(id: String, title: String, enabled: Bool) {
            self.id = id
            self.title = title
            self.enabled = enabled
        }
    }

    public var turns: [Turn]
    /// The conversation's state as the header says it (`thinking`, `idle`, `asking`…), or nil
    /// with none.
    public var state: String?
    /// The assistant is thinking: the `thinking…` row shows under the newest turn.
    public var thinking: Bool
    /// What the panel's field holds, and whether it has the keyboard's focus.
    public var input: String
    public var inputFocused: Bool
    /// Stop shows beside the field.
    public var stopShown: Bool
    public var buttons: [Button]
    /// The question card's sentence and the line under it as drawn, nil without a card or,
    /// for the note, when the card has no line under its sentence.
    public var question: String?
    public var note: String?
    /// The note cards on the panel's steps, oldest first, by the note's name (`gmrs-log.md`).
    public var notes: [String]

    enum CodingKeys: String, CodingKey {
        case turns, state, thinking, input, buttons, question, note, notes
        case inputFocused = "input_focused"
        case stopShown = "stop_shown"
    }

    public init(
        turns: [Turn] = [], state: String? = nil, thinking: Bool = false, input: String = "",
        inputFocused: Bool = false, stopShown: Bool = false, buttons: [Button] = [],
        question: String? = nil, note: String? = nil, notes: [String] = []
    ) {
        self.turns = turns
        self.state = state
        self.thinking = thinking
        self.input = input
        self.inputFocused = inputFocused
        self.stopShown = stopShown
        self.buttons = buttons
        self.question = question
        self.note = note
        self.notes = notes
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(turns, forKey: .turns)
        try c.encode(state, forKey: .state)
        try c.encode(thinking, forKey: .thinking)
        try c.encode(input, forKey: .input)
        try c.encode(inputFocused, forKey: .inputFocused)
        try c.encode(stopShown, forKey: .stopShown)
        try c.encode(buttons, forKey: .buttons)
        try c.encode(question, forKey: .question)
        try c.encode(note, forKey: .note)
        try c.encode(notes, forKey: .notes)
    }
}

/// `state`'s `decoders`: the Decoders place's page as drawn, while the place shows. Every key is
/// written, null when absent.
public struct ControlDecoders: Sendable, Equatable, Codable {
    /// The decoder selected, by manifest name, and the decoders the sidebar lists.
    public var decoder: String?
    public var listed: [String]
    /// The tab drawn and the tabs offered.
    public var tab: String
    public var tabs: [String]
    /// The newest job's state word (`Running`, `Stopped`…) and detail, null with none.
    public var state: String?
    public var detail: String?
    /// The placement line under Start while no job runs, null while one does.
    public var placement: String?
    /// Whether Start shows (no job runs) and whether it is enabled.
    public var startShown: Bool
    public var startEnabled: Bool
    /// How many records the page holds, and the log's newest rows as `N0CALL-3 position:
    /// <summary>`, newest first, at most twenty: the bottom row first, as `decoders.record.<n>`
    /// counts them.
    public var recordCount: Int
    public var rows: [String]
    /// How many of the log's rows are drawn as continuations of the row above them
    /// (`DecoderPages.continuations`): a long transmission's pieces after the first.
    public var continuations: Int
    /// Whether the log follows its newest record (false once the person scrolled up, until they
    /// are back at the bottom), and the jump button's words while it shows: `3 new`, `Latest`.
    public var logFollowing: Bool
    public var logJump: String?
    /// The transmitters as the table orders them, by the name each shows, and the selected one
    /// by `device_id`.
    public var transmitters: [String]
    public var selectedTransmitter: String?
    /// How many transmitters the page holds, and whether its map frames them itself (false once
    /// the person moved it, until Fit All).
    public var transmitterCount: Int
    public var mapFollowing: Bool
    /// The alerts in effect as their lines read.
    public var alerts: [String]
    /// The page's notice: the last start or stop the daemon refused.
    public var notice: String?
    /// The header's line while a job runs (`Running · 1090.000 MHz`), null while none does.
    public var header: String?
    /// The table's heads as drawn, left to right, and its rows in order, each the transmitter's
    /// name and its display columns as printed: `LEY303: 36000 · 470 · 135 · 2761`.
    public var tableHeads: [String]
    public var tableRows: [String]
    /// The kind the log's kind column is sized to, its widest; null while no record has a kind,
    /// when the log has no kind column.
    public var kindColumn: String?
    /// Whether the log has a transmitter column: while some record in it has a `device_id`.
    public var nameColumn: Bool
    /// The size of the inspected record's Raw group, null with no record inspected or when Raw
    /// is left out (`DecoderPages.showsRaw`).
    public var rawBytes: Int?
    /// The selected decoder's live watches as the sidebar words them, newest first: `fips
    /// contains 06009`.
    public var watches: [String]

    enum CodingKeys: String, CodingKey {
        case decoder, listed, tab, tabs, state, detail, placement, rows, continuations, transmitters
        case alerts
        case notice, header, watches
        case tableHeads = "table_heads"
        case tableRows = "table_rows"
        case kindColumn = "kind_column"
        case nameColumn = "name_column"
        case rawBytes = "raw_bytes"
        case startShown = "start_shown"
        case startEnabled = "start_enabled"
        case recordCount = "record_count"
        case selectedTransmitter = "selected_transmitter"
        case transmitterCount = "transmitter_count"
        case mapFollowing = "map_following"
        case logFollowing = "log_following"
        case logJump = "log_jump"
    }

    public init(
        decoder: String? = nil, listed: [String] = [], tab: String = "log", tabs: [String] = [],
        state: String? = nil, detail: String? = nil, placement: String? = nil,
        startShown: Bool = false, startEnabled: Bool = false, recordCount: Int = 0,
        rows: [String] = [], transmitters: [String] = [], selectedTransmitter: String? = nil,
        alerts: [String] = [], notice: String? = nil, header: String? = nil,
        tableHeads: [String] = [], tableRows: [String] = [], kindColumn: String? = nil,
        watches: [String] = [], transmitterCount: Int = 0, mapFollowing: Bool = true,
        logFollowing: Bool = true, logJump: String? = nil, nameColumn: Bool = false,
        rawBytes: Int? = nil, continuations: Int = 0
    ) {
        self.continuations = continuations
        self.nameColumn = nameColumn
        self.rawBytes = rawBytes
        self.logFollowing = logFollowing
        self.logJump = logJump
        self.watches = watches
        self.transmitterCount = transmitterCount
        self.mapFollowing = mapFollowing
        self.decoder = decoder
        self.listed = listed
        self.tab = tab
        self.tabs = tabs
        self.state = state
        self.detail = detail
        self.placement = placement
        self.startShown = startShown
        self.startEnabled = startEnabled
        self.recordCount = recordCount
        self.rows = rows
        self.transmitters = transmitters
        self.selectedTransmitter = selectedTransmitter
        self.alerts = alerts
        self.notice = notice
        self.header = header
        self.tableHeads = tableHeads
        self.tableRows = tableRows
        self.kindColumn = kindColumn
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(decoder, forKey: .decoder)
        try c.encode(listed, forKey: .listed)
        try c.encode(tab, forKey: .tab)
        try c.encode(tabs, forKey: .tabs)
        try c.encode(state, forKey: .state)
        try c.encode(detail, forKey: .detail)
        try c.encode(placement, forKey: .placement)
        try c.encode(startShown, forKey: .startShown)
        try c.encode(startEnabled, forKey: .startEnabled)
        try c.encode(recordCount, forKey: .recordCount)
        try c.encode(rows, forKey: .rows)
        try c.encode(continuations, forKey: .continuations)
        try c.encode(transmitters, forKey: .transmitters)
        try c.encode(selectedTransmitter, forKey: .selectedTransmitter)
        try c.encode(transmitterCount, forKey: .transmitterCount)
        try c.encode(mapFollowing, forKey: .mapFollowing)
        try c.encode(logFollowing, forKey: .logFollowing)
        try c.encode(logJump, forKey: .logJump)
        try c.encode(alerts, forKey: .alerts)
        try c.encode(notice, forKey: .notice)
        try c.encode(header, forKey: .header)
        try c.encode(tableHeads, forKey: .tableHeads)
        try c.encode(tableRows, forKey: .tableRows)
        try c.encode(kindColumn, forKey: .kindColumn)
        try c.encode(nameColumn, forKey: .nameColumn)
        try c.encode(rawBytes, forKey: .rawBytes)
        try c.encode(watches, forKey: .watches)
    }
}

/// `state`'s `decoding_rows`: one of the Radio sidebar's rows of a running decoder, as drawn.
public struct ControlDecodingRow: Sendable, Equatable, Codable {
    /// The decoder by manifest name, its title, and the count beside it (`12 records`).
    public var decoder: String
    public var title: String
    public var count: String

    public init(decoder: String, title: String, count: String) {
        self.decoder = decoder
        self.title = title
        self.count = count
    }
}

/// `state`'s `automations`: one of the Radio sidebar's automation rows, as drawn.
public struct ControlAutomationRow: Sendable, Equatable, Codable {
    /// Its name, its line (`Every hour · wakes the assistant`) and its counts (`not fired yet ·
    /// next 15:00`).
    public var name: String
    public var line: String
    public var fired: String
    /// What the row says in place of nothing: `waiting to ask you something`, why it ended; null
    /// for an automation that only waits.
    public var status: String?
    /// It ended and is drawn dimmed until it drops out.
    public var ended: Bool
    /// The SF Symbol before its name: `clock`, `dot.radiowaves.left.and.right`, `text.bubble`,
    /// `flag.checkered`.
    public var symbol: String
    /// The radio for a carrier `when`: `watching`, `live` (a carrier up, or listen or record on
    /// one) or `waiting`; null for any other `when`, and once it ended.
    public var radio: String?
    /// What it is on while live: `channel 18`, `462.5625 MHz`; null otherwise.
    public var carrier: String?
    /// How many of its recordings the Library lists; the row's `.recordings` opens the newest.
    public var recordings: Int

    public init(
        name: String, line: String, fired: String, status: String?, ended: Bool,
        symbol: String = "", radio: String? = nil, carrier: String? = nil, recordings: Int = 0
    ) {
        self.name = name
        self.line = line
        self.fired = fired
        self.status = status
        self.ended = ended
        self.symbol = symbol
        self.radio = radio
        self.carrier = carrier
        self.recordings = recordings
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(line, forKey: .line)
        try c.encode(fired, forKey: .fired)
        try c.encode(status, forKey: .status)
        try c.encode(ended, forKey: .ended)
        try c.encode(symbol, forKey: .symbol)
        try c.encode(radio, forKey: .radio)
        try c.encode(carrier, forKey: .carrier)
        try c.encode(recordings, forKey: .recordings)
    }

    enum CodingKeys: String, CodingKey {
        case name, line, fired, status, ended, symbol, radio, carrier, recordings
    }
}

/// `state`'s `claims`: one line of the Radio inspector's Claims group, as `ClaimWords.rows`
/// words it: who holds the claim (`job: APRS`), what it needs (`channel on 144.390 MHz`), whether
/// it is displaced and by whom (`paused by the app at 14:05`), and how many identical claims the
/// line folds.
public struct ControlClaim: Sendable, Equatable, Codable {
    public var who: String
    public var what: String
    public var displaced: Bool
    public var paused: String?
    public var count: Int

    public init(_ row: ClaimWords.Row) {
        who = row.who
        what = row.what
        displaced = row.displaced
        paused = row.paused
        count = row.count
    }
}

/// `state`'s `decoded`: one decoder's row in a recording's inspector as drawn, its label
/// (`Decoded` on the first, else empty), the decoder by manifest name, and its value
/// (`APRS · 7 records`).
public struct ControlDecodedRow: Sendable, Equatable, Codable {
    public var label: String
    public var decoder: String
    public var value: String

    public init(label: String, decoder: String, value: String) {
        self.label = label
        self.decoder = decoder
        self.value = value
    }
}

/// `state`'s `waterfall_tags`: one tag the waterfall draws, its name and frequency.
public struct ControlWaterfallTag: Sendable, Equatable, Codable {
    public var name: String
    public var hz: UInt64

    public init(name: String, hz: UInt64) {
        self.name = name
        self.hz = hz
    }
}

/// `state`'s `waterfall`: what the waterfall holds and the level terms it draws them with
/// (`WaterfallRows`), so a check can see that a mode change left the floor alone and that a
/// re-level began an epoch, which the masked picture cannot show.
public struct ControlWaterfall: Sendable, Equatable, Codable {
    /// Rows held.
    public var rows: Int
    /// Held rows drawn as a gap: the rows just after a move of the capture.
    public var gapRows: Int
    /// Level epochs begun since the feed started.
    public var epochs: Int
    /// Why the newest epoch began (`LevelEpochs.Reason`); null before the first row.
    public var epochReason: String?
    /// Whether the newest epoch's floor is measured and frozen.
    public var settled: Bool
    /// The floor the newest rows are coloured from, dBFS; null before the first row.
    public var floorDB: Double?
    /// The capture centres the held rows were captured at, newest first, each once.
    public var centersHz: [UInt64]
    /// The subscription's accumulation (`ROW_MAX`) and how many looks a row is the loudest of.
    public var accumulation: String
    public var looksPerRow: UInt32

    enum CodingKeys: String, CodingKey {
        case rows, epochs, settled, accumulation
        case gapRows = "gap_rows"
        case epochReason = "epoch_reason"
        case floorDB = "floor_db"
        case centersHz = "centers_hz"
        case looksPerRow = "looks_per_row"
    }

    public init(rows: WaterfallRows, accumulation: String, looksPerRow: UInt32) {
        let held = rows.heldSlots
        self.rows = held.count
        gapRows = held.filter { !rows.trusted[$0] }.count
        epochs = rows.levels.begun
        let current = rows.levels.current
        epochReason = current?.reason.rawValue
        settled = current?.settled ?? false
        let floor = current.map { rows.levels.floorDB(of: $0.id) } ?? .nan
        floorDB = floor.isNaN ? nil : Double(floor)
        var centres: [UInt64] = []
        for slot in held {
            if let c = rows.geometry[slot]?.centerHz, !centres.contains(c) { centres.append(c) }
        }
        centersHz = centres
        self.accumulation = accumulation
        self.looksPerRow = looksPerRow
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rows, forKey: .rows)
        try c.encode(gapRows, forKey: .gapRows)
        try c.encode(epochs, forKey: .epochs)
        try c.encode(epochReason, forKey: .epochReason)
        try c.encode(settled, forKey: .settled)
        try c.encode(floorDB, forKey: .floorDB)
        try c.encode(centersHz, forKey: .centersHz)
        try c.encode(accumulation, forKey: .accumulation)
        try c.encode(looksPerRow, forKey: .looksPerRow)
    }
}

/// `state`'s result: the window's view state as `AppSession` holds it. Every key is written,
/// null when absent, so a check can tell "no channel" from a key it misspelled.
public struct ControlViewState: Sendable, Equatable, Codable {
    /// `radio` or `library`.
    public var place: String
    public var tunedHz: UInt64?
    /// The tuned channel's mode as `ley` spells it (`nfm`), and its bandwidth.
    public var mode: String?
    public var bandwidthHz: UInt32?
    public var channelID: String?
    public var captureID: String?
    /// The band the radio is in, by its `bands.json` id, and the bookmark tuned, by name.
    public var band: String?
    public var bookmark: String?
    /// The sidebar rows drawn open, by id: the tuned row and one opened by its chevron.
    public var openRows: [String]
    public var filterQuery: String
    public var inspectorShown: Bool
    public var assistantShown: Bool
    /// The key window's first responder: its accessibility identifier, else its role and label;
    /// empty when nothing holds the focus.
    public var focused: String
    /// Every message the window shows: the notice, the error, the empty-state and
    /// out-of-capture words, the assistant's notice, then the inspector's lines under the channel
    /// (who changed it last, `Still recording …`).
    public var notices: [String]
    /// The popover open (`channels:<row id>`, `device_menu`), or empty.
    public var popover: String
    /// The Library's selected channel row and part.
    public var selectedRecordingChannel: String?
    public var selectedPart: String?
    /// The tone the tuned channel last heard, as the inspector writes it beside the bookmark's
    /// (`PL 100.0`, `DCS 023`), or nil before one is measured.
    public var heard: String?
    /// The last sweep's hits as the open row lists them, strongest first, by the name or
    /// frequency each shows.
    public var hits: [String]
    /// The transport's speaker: true when the window has no sink of its own on the channel and
    /// no other client's plays it.
    public var muted: Bool
    /// The window's own sink's volume, 0 to 1, or nil without one.
    public var volume: Double?
    /// Who plays the tuned channel: `own` (the window's sink), `other` (another client's) or
    /// `none`.
    public var sink: String
    public var window: ControlWindowSize?
    /// The insertion point in the sidebar's filter, in characters from its start, while the
    /// filter has the focus; nil otherwise.
    public var filterCaret: Int?
    public var settingsOpen: Bool
    public var alert: ControlAlert?
    public var view: ControlView?
    public var capture: ControlSpan?
    public var assistant: ControlAssistant?
    /// The tooltip of what the last `hover` rested on, or the charts' pointer readout while the
    /// pointer is over one; nil when neither shows.
    public var tooltip: String?
    /// The transport bar's words, or nil while the window shows no transport bar.
    public var transport: ControlTransport?
    /// The bookmarks on the tuned frequency in the sidebar's order, the first leading
    /// (`BookmarkGroup`); empty when none is.
    public var entries: [String]
    /// The sidebar's bookmark rows that read tuned, and the first of them as drawn, its name and
    /// count (`Club net +1`).
    public var tunedRows: Int
    public var tunedRow: String?
    /// The entry the inspector marks on air, on a frequency with several; nil when none is.
    public var onAirEntry: String?
    /// The names the transmissions log's rows are logged under, each once, sorted, joined by
    /// ` · `; nil when the rows name none (a frequency with one bookmark or none).
    public var logNames: String?
    /// The order of the sidebar's bookmark rows, `frequency` or `name` (`BookmarkSort`), and
    /// the rows under the open band rows as drawn, in that order (`Club net +1`).
    public var sort: String
    public var bookmarkRows: [String]
    /// The Library page's rows down its recent days, one a transmission: `over 2` for one over
    /// of a part that holds several, `file` for a whole part, then `: ` and its transcript line
    /// when it has one.
    public var libraryRows: [String]
    /// The selected Library part's recording, while the Library shows: Decode With's items by
    /// title, and the inspector's Decoded row for each decoder that ran over it.
    public var decodeWith: [String]
    public var decoded: [ControlDecodedRow]
    /// The Decoders place's page while it shows, else null.
    public var decoders: ControlDecoders?
    /// The Radio sidebar's rows of the running decoders, in its order; null when none runs and
    /// the sidebar has none.
    public var decodingRows: [ControlDecodingRow]?
    /// The Radio sidebar's automation rows, in its order; null when it shows none.
    public var automations: [ControlAutomationRow]?
    /// The tags the waterfall draws, newest first, while the Radio shows and View ▸ Show Decoded
    /// Names is on; null otherwise.
    public var waterfallTags: [ControlWaterfallTag]?
    /// The waterfall's rows and level terms while there is a capture; null otherwise.
    public var waterfall: ControlWaterfall?
    /// The tuned capture's claims as the Radio inspector lists them, in its order; null with no
    /// capture or none on it.
    public var claims: [ControlClaim]?

    enum CodingKeys: String, CodingKey {
        case place, mode, band, bookmark, focused, notices, popover, heard, hits, transport
        case view, capture
        case tunedHz = "tuned_hz"
        case bandwidthHz = "bandwidth_hz"
        case channelID = "channel_id"
        case captureID = "capture_id"
        case openRows = "open_rows"
        case filterQuery = "filter_query"
        case inspectorShown = "inspector_shown"
        case assistantShown = "assistant_shown"
        case selectedRecordingChannel = "selected_recording_channel"
        case selectedPart = "selected_part"
        case muted, volume, sink, window, alert, assistant, tooltip
        case filterCaret = "filter_caret"
        case settingsOpen = "settings_open"
        case entries
        case tunedRows = "tuned_rows"
        case tunedRow = "tuned_row"
        case onAirEntry = "on_air_entry"
        case logNames = "log_names"
        case sort
        case bookmarkRows = "bookmark_rows"
        case libraryRows = "library_rows"
        case decodeWith = "decode_with"
        case decoded
        case decoders
        case decodingRows = "decoding_rows"
        case automations
        case waterfallTags = "waterfall_tags"
        case waterfall
        case claims
    }

    public init(
        place: String, tunedHz: UInt64? = nil, mode: String? = nil, bandwidthHz: UInt32? = nil,
        channelID: String? = nil, captureID: String? = nil, band: String? = nil,
        bookmark: String? = nil, openRows: [String] = [], filterQuery: String = "",
        inspectorShown: Bool = false, assistantShown: Bool = false,
        focused: String = "", notices: [String] = [], popover: String = "",
        selectedRecordingChannel: String? = nil, selectedPart: String? = nil,
        heard: String? = nil, hits: [String] = [], muted: Bool = false, volume: Double? = nil,
        sink: String = "none", window: ControlWindowSize? = nil, filterCaret: Int? = nil,
        settingsOpen: Bool = false, alert: ControlAlert? = nil,
        view: ControlView? = nil, capture: ControlSpan? = nil, assistant: ControlAssistant? = nil,
        tooltip: String? = nil, transport: ControlTransport? = nil, entries: [String] = [],
        tunedRows: Int = 0, tunedRow: String? = nil, onAirEntry: String? = nil,
        logNames: String? = nil, sort: String = "frequency", bookmarkRows: [String] = [],
        libraryRows: [String] = [], decodeWith: [String] = [], decoded: [ControlDecodedRow] = [],
        decoders: ControlDecoders? = nil,
        decodingRows: [ControlDecodingRow]? = nil, automations: [ControlAutomationRow]? = nil,
        waterfallTags: [ControlWaterfallTag]? = nil,
        claims: [ControlClaim]? = nil, waterfall: ControlWaterfall? = nil
    ) {
        self.claims = claims
        self.waterfall = waterfall
        self.decodeWith = decodeWith
        self.decoded = decoded
        self.decoders = decoders
        self.decodingRows = decodingRows
        self.automations = automations
        self.waterfallTags = waterfallTags
        self.place = place
        self.tunedHz = tunedHz
        self.mode = mode
        self.bandwidthHz = bandwidthHz
        self.channelID = channelID
        self.captureID = captureID
        self.band = band
        self.bookmark = bookmark
        self.openRows = openRows
        self.filterQuery = filterQuery
        self.inspectorShown = inspectorShown
        self.assistantShown = assistantShown
        self.focused = focused
        self.notices = notices
        self.popover = popover
        self.selectedRecordingChannel = selectedRecordingChannel
        self.selectedPart = selectedPart
        self.heard = heard
        self.hits = hits
        self.muted = muted
        self.volume = volume
        self.sink = sink
        self.window = window
        self.filterCaret = filterCaret
        self.settingsOpen = settingsOpen
        self.alert = alert
        self.view = view
        self.capture = capture
        self.assistant = assistant
        self.tooltip = tooltip
        self.transport = transport
        self.entries = entries
        self.tunedRows = tunedRows
        self.tunedRow = tunedRow
        self.onAirEntry = onAirEntry
        self.logNames = logNames
        self.sort = sort
        self.bookmarkRows = bookmarkRows
        self.libraryRows = libraryRows
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        // `encode` of an optional writes null for nil, where the synthesized conformance
        // would leave the key out.
        try c.encode(place, forKey: .place)
        try c.encode(tunedHz, forKey: .tunedHz)
        try c.encode(mode, forKey: .mode)
        try c.encode(bandwidthHz, forKey: .bandwidthHz)
        try c.encode(channelID, forKey: .channelID)
        try c.encode(captureID, forKey: .captureID)
        try c.encode(band, forKey: .band)
        try c.encode(bookmark, forKey: .bookmark)
        try c.encode(openRows, forKey: .openRows)
        try c.encode(filterQuery, forKey: .filterQuery)
        try c.encode(inspectorShown, forKey: .inspectorShown)
        try c.encode(assistantShown, forKey: .assistantShown)
        try c.encode(focused, forKey: .focused)
        try c.encode(notices, forKey: .notices)
        try c.encode(popover, forKey: .popover)
        try c.encode(selectedRecordingChannel, forKey: .selectedRecordingChannel)
        try c.encode(selectedPart, forKey: .selectedPart)
        try c.encode(heard, forKey: .heard)
        try c.encode(hits, forKey: .hits)
        try c.encode(muted, forKey: .muted)
        try c.encode(volume, forKey: .volume)
        try c.encode(sink, forKey: .sink)
        try c.encode(window, forKey: .window)
        try c.encode(filterCaret, forKey: .filterCaret)
        try c.encode(settingsOpen, forKey: .settingsOpen)
        try c.encode(alert, forKey: .alert)
        try c.encode(view, forKey: .view)
        try c.encode(capture, forKey: .capture)
        try c.encode(assistant, forKey: .assistant)
        try c.encode(tooltip, forKey: .tooltip)
        try c.encode(transport, forKey: .transport)
        try c.encode(entries, forKey: .entries)
        try c.encode(tunedRows, forKey: .tunedRows)
        try c.encode(tunedRow, forKey: .tunedRow)
        try c.encode(onAirEntry, forKey: .onAirEntry)
        try c.encode(logNames, forKey: .logNames)
        try c.encode(sort, forKey: .sort)
        try c.encode(bookmarkRows, forKey: .bookmarkRows)
        try c.encode(libraryRows, forKey: .libraryRows)
        try c.encode(decodeWith, forKey: .decodeWith)
        try c.encode(decoded, forKey: .decoded)
        try c.encode(decoders, forKey: .decoders)
        try c.encode(decodingRows, forKey: .decodingRows)
        try c.encode(automations, forKey: .automations)
        try c.encode(waterfallTags, forKey: .waterfallTags)
        try c.encode(waterfall, forKey: .waterfall)
        try c.encode(claims, forKey: .claims)
    }
}

/// `commands.jsonl` as it grows: bytes appended since the last read go in, complete lines come
/// out, and a line the client has not finished writing waits for its newline.
public struct ControlLines: Sendable {
    private var pending = Data()

    public init() {}

    /// The complete lines in `appended` and what was held back before it, blank ones dropped.
    public mutating func append(_ appended: Data) -> [Data] {
        pending.append(appended)
        var lines: [Data] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            pending = Data(pending[pending.index(after: nl)...])
            let trimmed = String(decoding: line, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lines.append(Data(trimmed.utf8)) }
        }
        return lines
    }
}

#if canImport(ObjectiveC)
    /// What an Objective-C object answers to a message declared to return a string, read without
    /// trusting the declaration. The accessibility walk sends such messages to SwiftUI's own
    /// elements, and one answered `accessibilityLabel` with an object that is not a string: Swift's
    /// bridge to `String` raised an Objective-C exception, which unwound the main actor's task and
    /// left the concurrency runtime pointing into its freed stack, so the next `@objc` call AppKit
    /// made into the app (a view's `isFlipped`) crashed in the runtime's isolation check (the
    /// staged app's SIGSEGV of 2026-11-29). Swift cannot catch that exception, so nothing that could
    /// raise one is sent.
    public enum ObjCAnswer {
        /// The answer to `selector` as text: a string as it is, an attributed string's characters;
        /// nil when the object does not answer it or answers anything else.
        public static func text(_ object: AnyObject, _ selector: String) -> String? {
            text(of: answer(object, selector))
        }

        /// The object `object` answers to `selector`, a message taking no argument and returning an
        /// object; nil when it does not respond to it.
        public static func answer(_ object: AnyObject, _ selector: String) -> AnyObject? {
            guard let o = object as? NSObject else { return nil }
            let sel = NSSelectorFromString(selector)
            guard o.responds(to: sel) else { return nil }
            return o.perform(sel)?.takeUnretainedValue()
        }

        /// `value` as text when it is a string or an attributed string, else nil.
        public static func text(of value: AnyObject?) -> String? {
            if let s = value as? NSString { return s as String }
            if let a = value as? NSAttributedString { return a.string }
            return nil
        }
    }
#endif
