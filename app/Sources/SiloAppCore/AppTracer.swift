import Foundation

// An opt-in tracer for the app, after the tracer of `evmts/guillotine` (`src/tracer/`): a set
// of categories turned on from the environment, a fixed ring of the latest events kept for
// failure reports, a capture of every event as JSON lines within a budget, and checks that
// report a broken rule without stopping the app. Off by default: a call then returns before it
// builds any of its fields.

// ---------------------------------------------------------------------------------------------
// Categories
// ---------------------------------------------------------------------------------------------

/// The parts of the app an event or check belongs to.
public struct TraceCategory: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let input = TraceCategory(rawValue: 1 << 0)
    public static let hitTest = TraceCategory(rawValue: 1 << 1)
    public static let focus = TraceCategory(rawValue: 1 << 2)
    public static let panel = TraceCategory(rawValue: 1 << 3)
    public static let store = TraceCategory(rawValue: 1 << 4)
    public static let invariants = TraceCategory(rawValue: 1 << 5)
    public static let all: TraceCategory = [.input, .hitTest, .focus, .panel, .store, .invariants]

    /// Each category alone with its name, in the order of their bits.
    static let named: [(TraceCategory, String)] = [
        (.input, "input"), (.hitTest, "hittest"), (.focus, "focus"), (.panel, "panel"), (.store, "store"),
        (.invariants, "invariants"),
    ]

    /// The names of the categories in this set, in the order of their bits.
    public var names: [String] {
        Self.named.filter { contains($0.0) }.map(\.1)
    }

    /// The category one token of `SILO_TRACE` names, in any case; nil for any other token.
    public static func parse(_ token: String) -> TraceCategory? {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        if t == "all" { return .all }
        return named.first { $0.1 == t }?.0
    }
}

// ---------------------------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------------------------

/// Why the capture stopped before the run ended.
public enum TraceTruncationReason: String, Codable, Sendable, Equatable {
    case none, maxEvents, maxBytes, writeFailed
}

/// Which rule a failed check found broken.
public enum TraceFailureKind: String, Codable, Sendable, Equatable {
    case none, assertion, staleOverlayHit, orphanedFirstResponder, topBarClickIntercepted, panelLifecycleMismatch
    case keyWindowLost, secretRedactionViolation
}

/// One failed check.
public struct TraceFailureRecord: Codable, Sendable, Equatable {
    /// The longest message kept, in UTF-8 bytes.
    public static let maxMessageBytes = 512

    public let kind: TraceFailureKind
    public let seq: UInt64
    public let timestampMs: Int64
    /// At most `maxMessageBytes` bytes of UTF-8, cut between two characters.
    public let message: String

    public init(kind: TraceFailureKind, seq: UInt64, timestampMs: Int64, message: String) {
        self.kind = kind
        self.seq = seq
        self.timestampMs = timestampMs
        self.message = TraceText.bounded(message, maxBytes: Self.maxMessageBytes)
    }
}

/// One event: what happened, in which part of the app, with fields already cleared of secrets.
public struct TraceEvent: Codable, Sendable, Equatable {
    public let seq: UInt64
    public let timestampMs: Int64
    public let category: String
    public let name: String
    public let fields: [String: String]

    public init(seq: UInt64, timestampMs: Int64, category: String, name: String, fields: [String: String]) {
        self.seq = seq
        self.timestampMs = timestampMs
        self.category = category
        self.name = name
        self.fields = fields
    }
}

/// What a snapshot writes as one JSON line: why it was taken, the tracer's counts, the state
/// each dumper reported and the latest events.
struct TraceSnapshotRecord: Codable, Sendable, Equatable {
    let record: String
    let reason: String
    let timestampMs: Int64
    let stats: [String: String]
    let lastFailure: TraceFailureRecord?
    let state: [String: [String: String]]
    let ring: [TraceEvent]
}

// ---------------------------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------------------------

/// What the tracer records, and where. `fromEnvironment` reads it from `SILO_TRACE`,
/// `SILO_TRACE_FILE`, `SILO_TRACE_MAX_EVENTS`, `SILO_TRACE_MAX_BYTES` and `SILO_TRACE_RING`.
public struct TracerConfig: Sendable, Equatable {
    public static let defaultMaxEvents = 100_000
    public static let defaultMaxBytes = 64 * 1024 * 1024
    public static let ringCapacityRange = 1...4096

    public var enabled: Bool
    public var categories: TraceCategory
    /// Runs the checks of `assert`.
    public var enableValidation: Bool
    /// Captures every event as a JSON line, within `maxEvents` and `maxBytes`.
    public var enableStepCapture: Bool
    /// Writes every event to standard error when the capture goes nowhere else.
    public var enableDebugLogging: Bool
    /// The number of latest events a failure report shows, in `ringCapacityRange`.
    public var ringBufferCapacity: Int
    /// The most events captured; nil for no bound.
    public var maxEvents: Int?
    /// The most bytes of JSON lines captured; nil for no bound.
    public var maxBytes: Int?
    /// The file the JSON lines are added to.
    public var outputPath: String?
    /// Keeps the captured events in `AppTracer.capturedEvents` too, within the same budget.
    public var retainInMemory: Bool

    public init(
        enabled: Bool = false,
        categories: TraceCategory = [],
        enableValidation: Bool = false,
        enableStepCapture: Bool = false,
        enableDebugLogging: Bool = false,
        ringBufferCapacity: Int = 64,
        maxEvents: Int? = TracerConfig.defaultMaxEvents,
        maxBytes: Int? = TracerConfig.defaultMaxBytes,
        outputPath: String? = nil,
        retainInMemory: Bool = false
    ) {
        self.enabled = enabled
        self.categories = categories
        self.enableValidation = enableValidation
        self.enableStepCapture = enableStepCapture
        self.enableDebugLogging = enableDebugLogging
        self.ringBufferCapacity = Self.clampRing(ringBufferCapacity)
        self.maxEvents = maxEvents
        self.maxBytes = maxBytes
        self.outputPath = outputPath
        self.retainInMemory = retainInMemory
    }

    public static let disabled = TracerConfig()
    public static let debug = TracerConfig(
        enabled: true, categories: .all, enableValidation: true, enableStepCapture: false, enableDebugLogging: true)
    public static let full = TracerConfig(
        enabled: true, categories: .all, enableValidation: true, enableStepCapture: true, enableDebugLogging: false)

    static func clampRing(_ n: Int) -> Int {
        min(max(n, ringCapacityRange.lowerBound), ringCapacityRange.upperBound)
    }

    /// The configuration the environment asks for. Tracing is off unless `SILO_TRACE` names a
    /// preset or at least one category; the other variables alone turn nothing on.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> TracerConfig {
        let mode = (env["SILO_TRACE"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        var config: TracerConfig
        switch mode {
        case "", "0", "off", "false", "no", "disabled":
            return .disabled
        case "1", "on", "true", "yes", "debug":
            config = .debug
        case "full", "all":
            config = .full
        default:
            let categories = mode.split(separator: ",").compactMap { parse(String($0)) }
                .reduce(into: TraceCategory()) { $0.formUnion($1) }
            // A value that names no category is a mistake, not a request to trace nothing.
            guard !categories.isEmpty else { return .disabled }
            config = TracerConfig(
                enabled: true, categories: categories, enableValidation: categories.contains(.invariants),
                enableStepCapture: true)
        }
        if let file = env["SILO_TRACE_FILE"]?.trimmingCharacters(in: .whitespaces), !file.isEmpty {
            config.outputPath = file
            if config.enabled { config.enableStepCapture = true }
        }
        if let bound = bound(env["SILO_TRACE_MAX_EVENTS"]) { config.maxEvents = bound }
        if let bound = bound(env["SILO_TRACE_MAX_BYTES"]) { config.maxBytes = bound }
        if let ring = env["SILO_TRACE_RING"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), ring > 0 {
            config.ringBufferCapacity = clampRing(ring)
        }
        return config
    }

    private static func parse(_ token: String) -> TraceCategory? {
        TraceCategory.parse(token)
    }

    /// A bound read from the environment: `0` or `none` for no bound, a positive number for
    /// that bound, and nil (keep the default) for anything else.
    private static func bound(_ raw: String?) -> Int?? {
        guard let text = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return nil }
        if text == "0" || text == "none" { return .some(nil) }
        guard let n = Int(text), n > 0 else { return nil }
        return .some(n)
    }
}


// ---------------------------------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------------------------------

/// Bounds and escapes for what the tracer writes, so one value can neither grow without end
/// nor forge a line or a terminal sequence.
public enum TraceText {
    /// The longest field value kept, in UTF-8 bytes.
    public static let maxFieldValueBytes = 1024
    /// The longest field name kept, in UTF-8 bytes.
    public static let maxFieldNameBytes = 128
    /// The most fields one event or one dumper keeps: the first ones by sorted name.
    public static let maxFieldCount = 64
    /// The longest event name, snapshot reason or category kept, in UTF-8 bytes.
    public static let maxNameBytes = 256
    /// The field that says how many fields past `maxFieldCount` were left out.
    public static let droppedFieldsKey = "trace.droppedFields"

    /// The longest prefix of `text` of at most `maxBytes` UTF-8 bytes that ends between two
    /// characters, so no emoji sequence or combining mark is split.
    public static func bounded(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let size = text.utf8.distance(from: end, to: next)
            guard bytes + size <= maxBytes else { break }
            bytes += size
            end = next
        }
        return String(text[..<end])
    }

    /// `fields` with at most `maxFieldCount` fields, the first by sorted name, each name and
    /// value bounded. When fields were left out, `droppedFieldsKey` says how many.
    public static func boundedFields(_ fields: [String: String]) -> [String: String] {
        let fits = fields.count <= maxFieldCount
            && fields.allSatisfy { $0.key.utf8.count <= maxFieldNameBytes && $0.value.utf8.count <= maxFieldValueBytes }
        if fits { return fields }
        var out: [String: String] = [:]
        let keys = fields.keys.sorted()
        for key in keys.prefix(maxFieldCount) {
            out[bounded(key, maxBytes: maxFieldNameBytes)] = bounded(fields[key] ?? "", maxBytes: maxFieldValueBytes)
        }
        if keys.count > maxFieldCount { out[droppedFieldsKey] = String(keys.count - maxFieldCount) }
        return out
    }

    /// `text` with a backslash, a line break, a tab and every other control character written
    /// as an escape, so it stays on one line and sends nothing to a terminal.
    public static func escaped(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: needsEscape) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out.append(contentsOf: #"\\"#.unicodeScalars)
            case "\n": out.append(contentsOf: #"\n"#.unicodeScalars)
            case "\r": out.append(contentsOf: #"\r"#.unicodeScalars)
            case "\t": out.append(contentsOf: #"\t"#.unicodeScalars)
            default:
                if isControl(scalar) { out.append(contentsOf: hexEscape(scalar).unicodeScalars) } else { out.append(scalar) }
            }
        }
        return String(out)
    }

    /// A JSON line with the control characters JSON leaves as they are (DEL and the C1 range)
    /// written as `\u` escapes, which JSON reads back as the same characters.
    static func escapedControlsInJSON(_ line: String) -> String {
        guard line.unicodeScalars.contains(where: { isControl($0) && $0.value >= 0x7F }) else { return line }
        var out = String.UnicodeScalarView()
        for scalar in line.unicodeScalars {
            if isControl(scalar), scalar.value >= 0x7F {
                out.append(contentsOf: hexEscape(scalar).unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// C0 controls, DEL and C1 controls: a terminal may act on any of them.
    static func isControl(_ s: Unicode.Scalar) -> Bool {
        s.value < 0x20 || (0x7F...0x9F).contains(s.value)
    }

    private static func needsEscape(_ s: Unicode.Scalar) -> Bool {
        s == "\\" || isControl(s)
    }

    private static func hexEscape(_ s: Unicode.Scalar) -> String {
        let hex = String(s.value, radix: 16, uppercase: true)
        return #"\u"# + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
    }
}

// ---------------------------------------------------------------------------------------------
// Ring buffer
// ---------------------------------------------------------------------------------------------

/// The latest `capacity` events: a write past capacity replaces the oldest.
public struct TraceRingBuffer: Sendable {
    public let capacity: Int
    public private(set) var count: Int = 0
    private var slots: [TraceEvent?]
    /// The slot the next write goes to.
    private var next = 0

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
        slots = Array(repeating: nil, count: self.capacity)
    }

    public mutating func write(_ event: TraceEvent) {
        slots[next] = event
        next = (next + 1) % capacity
        count = min(count + 1, capacity)
    }

    public mutating func clear() {
        slots = Array(repeating: nil, count: capacity)
        next = 0
        count = 0
    }

    /// The events held, oldest first.
    public func ordered() -> [TraceEvent] {
        let start = (next - count + capacity) % capacity
        return (0..<count).compactMap { slots[(start + $0) % capacity] }
    }

    /// The events held as a plain text table, oldest first, with each event's fields sorted
    /// by name. Every name and value is escaped, so each event stays on its own line and the
    /// table sends nothing to a terminal.
    public func prettyPrint() -> String {
        let events = ordered()
        guard !events.isEmpty else { return "(no trace events)" }
        var lines = ["seq       time_ms        category    name"]
        for e in events {
            var line = pad(String(e.seq), 10) + pad(String(e.timestampMs), 15) + pad(TraceText.escaped(e.category), 12)
                + TraceText.escaped(e.name)
            let fields = e.fields.keys.sorted().map { "\(TraceText.escaped($0))=\(TraceText.escaped(e.fields[$0] ?? ""))" }
            if !fields.isEmpty { line += "  " + fields.joined(separator: " ") }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }
}

// ---------------------------------------------------------------------------------------------
// Redaction
// ---------------------------------------------------------------------------------------------

/// Clears secrets out of an event's fields before the tracer keeps them anywhere. Field names
/// are compared in their compatibility form, in lowercase, with only their letters and digits,
/// so `api-key`, `API_KEY`, `api:key`, `ＡＰＩ＿ＫＥＹ` and `apiKey` are one name.
public enum TraceRedaction {
    public static let redactedToken = "<redacted>"

    /// Parts of a field's name that always mean its value may be a secret.
    static let sensitiveParts = [
        "secretvalue", "password", "passwd", "passphrase", "token", "authorization", "cookie", "credential",
        "privatekey", "apikey", "rawchars", "typedtext", "pasteboard", "paste", "stringvalue", "keystroke",
        "bearer",
    ]
    /// A name holding `secret` may hold a secret, except these, which only say which secret or
    /// how many.
    static let structuralSecretNames: Set<String> = ["secretname", "secretid", "secretcount", "secrets", "secretfieldactive"]
    /// Parts of the names of fields that hold what the person types: a secret while a secret's
    /// field has the keyboard.
    static let typedParts = ["characters", "chars", "text", "value", "input", "clipboard"]

    /// `fields` with the value of every field that may hold a secret replaced by
    /// `redactedToken`. Names that only say which secret or key, such as `secretName` or
    /// `keyName`, are kept.
    public static func sanitizeFields(_ fields: [String: String], secretFieldActive: Bool = false) -> [String: String] {
        var out = fields
        for key in fields.keys where isSensitive(key, secretFieldActive: secretFieldActive) {
            out[key] = redactedToken
        }
        return out
    }

    static func isSensitive(_ key: String, secretFieldActive: Bool) -> Bool {
        let k = normalized(key)
        // The app names its fields in ASCII. A letter that is still outside ASCII once folded,
        // such as a Cyrillic `а` in `pаssword`, may stand for a Latin one, so the name is not
        // compared but redacted.
        if !k.unicodeScalars.allSatisfy(\.isASCII) { return true }
        if sensitiveParts.contains(where: { k.contains($0) }) { return true }
        if k.contains("secret"), !structuralSecretNames.contains(k) { return true }
        return secretFieldActive && typedParts.contains(where: { k.contains($0) })
    }

    /// `key` in its compatibility form (NFKC), in lowercase, with only its letters and digits:
    /// full-width and mathematical letters and a long `ſ` become the ASCII letters they stand
    /// for, and any other character, a colon, a slash or an invisible space as much as `_`, only
    /// separates words.
    static func normalized(_ key: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in key.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
        where scalar.properties.isAlphabetic || scalar.properties.generalCategory == .decimalNumber {
            out.append(scalar)
        }
        return String(out)
    }
}

// ---------------------------------------------------------------------------------------------
// Tracer
// ---------------------------------------------------------------------------------------------

/// Records events and checks rules, as `config` says. Every call returns at once when tracing,
/// or the event's category, is off, before building its fields.
///
/// Every line the tracer writes, to the file, the sink or standard error, counts against one
/// budget: `maxEvents` events and `maxBytes` bytes. Once the budget is spent the tracer says so
/// once and writes nothing more until `reset`.
@MainActor
public final class AppTracer {
    public static let shared = AppTracer(config: .fromEnvironment())
    /// The most failures kept in `failures`, and the most failures that write a snapshot.
    public static let failureCapacity = 256

    public let config: TracerConfig

    @inline(__always) public var isEnabled: Bool { config.enabled }

    /// Every event recorded since the start or the last `reset`, captured or not.
    public private(set) var eventCount: UInt64 = 0
    public private(set) var failedChecks: UInt64 = 0
    public private(set) var lastFailure: TraceFailureRecord?
    /// The first `failureCapacity` failures.
    public private(set) var failures: [TraceFailureRecord] = []
    /// The capture stopped: a bound was reached or the file could not be written.
    public private(set) var truncated: Bool = false
    public private(set) var truncationReason: TraceTruncationReason = .none
    /// Events captured since the start or the last `reset`.
    public private(set) var capturedCount: Int = 0
    /// The bytes written: every line the budget let through, each written form counted once.
    /// With a file, it starts at the size the file already had when it was opened, so the file
    /// never grows past `maxBytes`, however many runs add to it.
    public private(set) var capturedBytes: Int = 0
    /// The events captured, when `config.retainInMemory`.
    public private(set) var capturedEvents: [TraceEvent] = []
    public private(set) var ringBuffer: TraceRingBuffer
    /// A field that takes a secret has the keyboard: every event, check and snapshot keeps the
    /// fields of what is typed as `<redacted>` until it is turned off.
    public private(set) var isSecretFieldActive: Bool = false

    /// Where text for standard error goes. Tests replace it to read what would be written.
    var standardError: (String) -> Void = { AppTracer.writeToStandardError($0) }

    private let sink: ((String) -> Void)?
    private let nowMs: () -> Int64
    private var dumpers: [String: @MainActor () -> [String: String]?] = [:]
    /// The open file, or -1.
    private var fileDescriptor: Int32 = -1
    /// The file was asked for and could not be opened or written: nothing more goes to it.
    private var fileFailed = false
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public init(
        config: TracerConfig,
        sink: ((String) -> Void)? = nil,
        nowMs: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
    ) {
        self.config = config
        self.sink = sink
        self.nowMs = nowMs
        ringBuffer = TraceRingBuffer(capacity: TracerConfig.clampRing(config.ringBufferCapacity))
    }

    isolated deinit {
        closeFile()
    }

    /// Says whether a field that takes a secret has the keyboard. While it does, fields of
    /// what is typed are redacted whatever each call says.
    public func setSecretFieldActive(_ active: Bool) {
        isSecretFieldActive = active
    }

    // -----------------------------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------------------------

    /// Records one event of `category`. `fields` is built only when the category is traced.
    /// While `secretFieldActive` or `isSecretFieldActive`, fields that hold what is typed are
    /// kept as `<redacted>`. `name` is never redacted: it must be a fixed text of the code,
    /// never one built from what the person typed or from a secret.
    public func record(
        category: TraceCategory,
        name: String,
        secretFieldActive: Bool = false,
        fields: @autoclosure () -> [String: String] = [:]
    ) {
        guard config.enabled, !category.isEmpty, config.categories.contains(category) else { return }
        emit(
            category: category.names.joined(separator: ","), name: name,
            fields: prepared(fields(), secretFieldActive: isSecretFieldActive || secretFieldActive))
    }

    /// Fields cleared of secrets, then bounded.
    private func prepared(_ fields: [String: String], secretFieldActive: Bool) -> [String: String] {
        TraceText.boundedFields(TraceRedaction.sanitizeFields(fields, secretFieldActive: secretFieldActive))
    }

    private func emit(category: String, name: String, fields: [String: String]) {
        eventCount += 1
        let event = TraceEvent(
            seq: eventCount, timestampMs: nowMs(), category: category,
            name: TraceText.bounded(name, maxBytes: TraceText.maxNameBytes), fields: fields)
        ringBuffer.write(event)
        capture(event)
    }

    /// Lines go to standard error when nothing else takes them: the file and the sink are
    /// absent, and either debug logging is on or captured events would otherwise go nowhere.
    private var eventsGoToStandardError: Bool {
        guard config.outputPath == nil, sink == nil else { return false }
        return config.enableDebugLogging || (config.enableStepCapture && !config.retainInMemory)
    }

    /// Writes `event` where the capture goes, within the budget. The event bound is checked
    /// before anything is encoded; an event counts only once every write of it went through.
    private func capture(_ event: TraceEvent) {
        let toStandardError = eventsGoToStandardError
        guard config.enableStepCapture || toStandardError, !truncated else { return }
        if let max = config.maxEvents, capturedCount + 1 > max {
            truncate(.maxEvents)
            return
        }
        if config.enableStepCapture, config.outputPath != nil, !openFileIfNeeded() {
            truncate(.writeFailed)
            return
        }
        let json = config.enableStepCapture ? jsonLine(event) : nil
        if config.enableStepCapture, json == nil { return }
        var text: String?
        if toStandardError { text = config.enableDebugLogging ? compact(event) : json }
        let size = (json?.utf8.count ?? 0) + (text != nil && text != json ? text?.utf8.count ?? 0 : 0)
        if let max = config.maxBytes, capturedBytes + size > max {
            truncate(.maxBytes)
            return
        }
        if let json {
            if config.outputPath != nil, !writeFile(json) { return }
            sink?(json)
            if config.retainInMemory { capturedEvents.append(event) }
        }
        if let text { standardError(text) }
        capturedCount += 1
        capturedBytes += size
    }

    /// Stops the capture for `reason`, once, and says so in one line: to the file when it has
    /// room, to the sink, and to standard error when there is no sink and the file failed or
    /// events went to standard error.
    private func truncate(_ reason: TraceTruncationReason) {
        guard !truncated else { return }
        let toStandardError = eventsGoToStandardError
        truncated = true
        truncationReason = reason
        // Seq 0: the notice is the tracer's own line, not one of the events.
        let notice = TraceEvent(
            seq: 0, timestampMs: nowMs(), category: "trace", name: "trace.truncated",
            fields: ["reason": reason.rawValue, "capturedCount": String(capturedCount),
                     "capturedBytes": String(capturedBytes)])
        guard let line = jsonLine(notice) else { return }
        if fileDescriptor >= 0, config.maxBytes.map({ capturedBytes + line.utf8.count <= $0 }) ?? true {
            _ = writeFile(line)
        }
        sink?(line)
        if sink == nil, reason == .writeFailed || toStandardError {
            standardError(
                "[trace] capture stopped: \(reason.rawValue) after \(capturedCount) events, \(capturedBytes) bytes\n")
        }
    }

    private func jsonLine(_ value: some Encodable) -> String? {
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return nil }
        return TraceText.escapedControlsInJSON(text) + "\n"
    }

    private func compact(_ e: TraceEvent) -> String {
        let fields = e.fields.keys.sorted()
            .map { "\(TraceText.escaped($0))=\(TraceText.escaped(e.fields[$0] ?? ""))" }.joined(separator: " ")
        return "[trace \(e.seq) \(TraceText.escaped(e.category))] \(TraceText.escaped(e.name))"
            + (fields.isEmpty ? "" : " " + fields) + "\n"
    }

    // -----------------------------------------------------------------------------------------
    // The file
    // -----------------------------------------------------------------------------------------

    /// Opens the file on its first use: its missing folders are made readable by this user
    /// only, and it is opened to add to, never through a link, without waiting on a pipe. Only
    /// a regular file of this user that no one else may read or write, with no other name, is
    /// kept; anything else fails, and the capture is cut. An existing file is added to, and its
    /// size counts against `maxBytes`.
    private func openFileIfNeeded() -> Bool {
        if fileDescriptor >= 0 { return true }
        guard !fileFailed, let path = config.outputPath else { return false }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            fileFailed = true
            return false
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            fileFailed = true
            return false
        }
        var st = stat()
        // One link only: a hard link made in a folder others can write to may name any file of
        // this user's that its maker can reach by path.
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(), st.st_mode & 0o077 == 0,
              st.st_nlink == 1
        else {
            close(fd)
            fileFailed = true
            return false
        }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        fileDescriptor = fd
        capturedBytes += Int(clamping: max(st.st_size, 0))
        return true
    }

    /// Adds `line` to the file. A failure closes it, marks the capture cut, and never stops
    /// the app.
    private func writeFile(_ line: String) -> Bool {
        guard openFileIfNeeded() else { return false }
        if Self.writeAll(fileDescriptor, line) { return true }
        closeFile()
        fileFailed = true
        truncate(.writeFailed)
        return false
    }

    private func closeFile() {
        if fileDescriptor >= 0 { close(fileDescriptor) }
        fileDescriptor = -1
    }

    /// Writes every byte of `text` to `fd`, again after an interrupt. False on any error,
    /// a closed pipe included: the descriptors it writes to never raise `SIGPIPE`.
    nonisolated static func writeAll(_ fd: Int32, _ text: String) -> Bool {
        var text = text
        return text.withUTF8 { buffer -> Bool in
            guard var p = buffer.baseAddress else { return true }
            var left = buffer.count
            while left > 0 {
                let n = write(fd, p, left)
                if n > 0 {
                    p += n
                    left -= n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Standard error, set once so that a closed pipe returns an error instead of `SIGPIPE`.
    private static let standardErrorPrepared: Void = {
        _ = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1)
    }()

    static func writeToStandardError(_ text: String) {
        _ = standardErrorPrepared
        _ = writeAll(STDERR_FILENO, text)
    }

    // -----------------------------------------------------------------------------------------
    // Checks
    // -----------------------------------------------------------------------------------------

    /// Checks a rule. `condition` runs only when tracing and checks are on; when it is false,
    /// the failure is recorded as `fail` records it, and the app goes on. `message` is never
    /// redacted: it must be a fixed text of the code, never one built from what the person
    /// typed or from a secret.
    public func assert(
        _ condition: @autoclosure () -> Bool,
        kind: TraceFailureKind = .assertion,
        _ message: @autoclosure () -> String,
        secretFieldActive: Bool = false,
        fields: @autoclosure () -> [String: String] = [:]
    ) {
        guard config.enabled, config.enableValidation else { return }
        if !condition() { fail(kind: kind, message: message(), secretFieldActive: secretFieldActive, fields: fields()) }
    }

    /// Records a broken rule: counts it, keeps it while fewer than `failureCapacity` are kept,
    /// records an `invariant.fail` event in any category, and writes a snapshot for each of the
    /// first `failureCapacity` failures while the capture runs. `fields` are redacted as
    /// `record` redacts them; `message` is not, and must be a fixed text of the code.
    public func fail(
        kind: TraceFailureKind, message: String, secretFieldActive: Bool = false, fields: [String: String] = [:]
    ) {
        guard config.enabled else { return }
        failedChecks += 1
        let failure = TraceFailureRecord(kind: kind, seq: eventCount + 1, timestampMs: nowMs(), message: message)
        lastFailure = failure
        let reports = failures.count < Self.failureCapacity
        if reports { failures.append(failure) }
        var eventFields = prepared(fields, secretFieldActive: isSecretFieldActive || secretFieldActive)
        eventFields["kind"] = kind.rawValue
        eventFields["message"] = failure.message
        emit(category: "invariants", name: "invariant.fail", fields: eventFields)
        if reports, !truncated { _ = snapshot(reason: "failure:\(kind.rawValue)", wantsReport: false) }
    }

    // -----------------------------------------------------------------------------------------
    // Snapshots
    // -----------------------------------------------------------------------------------------

    /// Adds a part of the app whose state every snapshot shows, under `name`. One added again
    /// under the same name replaces the first. A dumper that returns nil is gone, such as a
    /// part released since: it is left out and removed. A dumper reports counts, names and
    /// states only; its fields are redacted as they would be while a secret's field has the
    /// keyboard.
    public func registerStateDumper(name: String, dumper: @escaping @MainActor () -> [String: String]?) {
        dumpers[name] = dumper
    }

    public func unregisterStateDumper(name: String) {
        dumpers[name] = nil
    }

    /// The tracer's counts, the state of every part added with `registerStateDumper` and the
    /// latest events, as text, or "" when tracing is off, in which case no dumper runs. While
    /// the capture runs, it is also written as one JSON line where the capture goes, or as text
    /// to standard error when it goes nowhere, within the byte bound. `reason` must be a fixed
    /// text of the code.
    @discardableResult
    public func dumpSnapshot(reason: String) -> String {
        guard config.enabled else { return "" }
        return snapshot(reason: reason, wantsReport: true) ?? ""
    }

    private func snapshot(reason rawReason: String, wantsReport: Bool) -> String? {
        let reason = TraceText.bounded(rawReason, maxBytes: TraceText.maxNameBytes)
        var state: [String: [String: String]] = [:]
        for name in dumpers.keys.sorted() {
            guard let dumper = dumpers[name] else { continue }
            guard let values = dumper() else {
                dumpers[name] = nil
                continue
            }
            state[TraceText.bounded(name, maxBytes: TraceText.maxNameBytes)] = prepared(values, secretFieldActive: true)
        }
        let stats = [
            "eventCount": String(eventCount), "failedChecks": String(failedChecks), "truncated": String(truncated),
            "truncationReason": truncationReason.rawValue, "capturedCount": String(capturedCount),
            "capturedBytes": String(capturedBytes),
        ]
        let hasDestination = config.outputPath != nil || sink != nil
        let report = wantsReport || (!hasDestination && !truncated) ? text(reason: reason, stats: stats, state: state) : nil
        guard !truncated else { return report }
        if hasDestination {
            let record = TraceSnapshotRecord(
                record: "snapshot", reason: reason, timestampMs: nowMs(), stats: stats, lastFailure: lastFailure,
                state: state, ring: ringBuffer.ordered())
            if let line = jsonLine(record) { deliverSnapshot(line) }
        } else if let report {
            deliverSnapshot(nil, text: report)
        }
        return report
    }

    private func text(reason: String, stats: [String: String], state: [String: [String: String]]) -> String {
        var lines = ["silo trace snapshot: \(TraceText.escaped(reason))"]
        lines += stats.keys.sorted().map { "  \($0) = \(stats[$0] ?? "")" }
        if let f = lastFailure {
            lines.append("last failure: \(f.kind.rawValue) at #\(f.seq): \(TraceText.escaped(f.message))")
        } else {
            lines.append("last failure: none")
        }
        for name in state.keys.sorted() {
            lines.append("[\(TraceText.escaped(name))]")
            let values = state[name] ?? [:]
            lines += values.keys.sorted().map { "  \(TraceText.escaped($0)) = \(TraceText.escaped(values[$0] ?? ""))" }
        }
        lines.append("latest events (\(ringBuffer.count) of \(ringBuffer.capacity)):")
        lines.append(ringBuffer.prettyPrint())
        return lines.joined(separator: "\n") + "\n"
    }

    /// A snapshot counts against the byte bound, not the event bound: a snapshot that would
    /// pass the byte bound stops the capture instead. `line` goes to the file and the sink;
    /// `text`, when there is neither, to standard error.
    private func deliverSnapshot(_ line: String?, text: String? = nil) {
        guard !truncated else { return }
        if line != nil, config.outputPath != nil, !openFileIfNeeded() {
            truncate(.writeFailed)
            return
        }
        let size = (line ?? text ?? "").utf8.count
        if let max = config.maxBytes, capturedBytes + size > max {
            truncate(.maxBytes)
            return
        }
        if let line {
            if config.outputPath != nil, !writeFile(line) { return }
            sink?(line)
        } else if let text {
            standardError(text)
        }
        capturedBytes += size
    }

    // -----------------------------------------------------------------------------------------
    // Upkeep
    // -----------------------------------------------------------------------------------------

    /// Writes what the file holds to disk.
    public func flush() {
        if fileDescriptor >= 0 { _ = fsync(fileDescriptor) }
    }

    /// Clears every count, event and failure, so the tracer starts again. Dumpers stay. The
    /// file is closed, and opened again on the next write, its size counted again; a file that
    /// failed is tried again.
    public func reset() {
        eventCount = 0
        failedChecks = 0
        lastFailure = nil
        failures = []
        truncated = false
        truncationReason = .none
        capturedCount = 0
        capturedBytes = 0
        capturedEvents = []
        ringBuffer.clear()
        closeFile()
        fileFailed = false
    }
}
