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
    /// At most `maxMessageBytes` bytes of UTF-8, cut between two scalars.
    public let message: String

    public init(kind: TraceFailureKind, seq: UInt64, timestampMs: Int64, message: String) {
        self.kind = kind
        self.seq = seq
        self.timestampMs = timestampMs
        self.message = Self.bounded(message, maxBytes: Self.maxMessageBytes)
    }

    /// The longest prefix of `text` of at most `maxBytes` UTF-8 bytes that ends on a scalar.
    static func bounded(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let size = UTF8.width(scalar)
            guard bytes + size <= maxBytes else { break }
            bytes += size
            scalars.append(scalar)
        }
        return String(scalars)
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
    /// by name. No terminal colors, so a file holds it as it is.
    public func prettyPrint() -> String {
        let events = ordered()
        guard !events.isEmpty else { return "(no trace events)" }
        var lines = ["seq       time_ms        category    name"]
        for e in events {
            var line = pad(String(e.seq), 10) + pad(String(e.timestampMs), 15) + pad(e.category, 12) + e.name
            let fields = e.fields.keys.sorted().map { "\($0)=\(e.fields[$0] ?? "")" }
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

/// Clears secrets out of an event's fields before the tracer keeps them anywhere.
public enum TraceRedaction {
    public static let redactedToken = "<redacted>"

    /// Parts of a field's name that always mean its value may be a secret.
    static let sensitiveParts = [
        "secret_value", "secretvalue", "password", "token", "authorization", "cookie", "credential", "private_key",
        "privatekey", "api_key", "apikey", "raw_chars", "typed_text",
    ]
    /// Names of fields that hold what the person types: a secret while a secret's field has
    /// the keyboard.
    static let typedNames: Set<String> = ["characters", "chars", "text", "value", "input", "clipboard"]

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
        let k = key.lowercased()
        if sensitiveParts.contains(where: { k.contains($0) }) { return true }
        return secretFieldActive && typedNames.contains(k)
    }
}

// ---------------------------------------------------------------------------------------------
// Tracer
// ---------------------------------------------------------------------------------------------

/// Records events and checks rules, as `config` says. Every call returns at once when tracing,
/// or the event's category, is off, before building its fields.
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
    /// Events captured, and the bytes of their JSON lines.
    public private(set) var capturedCount: Int = 0
    public private(set) var capturedBytes: Int = 0
    /// The events captured, when `config.retainInMemory`.
    public private(set) var capturedEvents: [TraceEvent] = []
    public private(set) var ringBuffer: TraceRingBuffer

    private let sink: ((String) -> Void)?
    private let nowMs: () -> Int64
    private var dumpers: [String: @MainActor () -> [String: String]] = [:]
    private var file: FileHandle?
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

    // -----------------------------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------------------------

    /// Records one event of `category`. `fields` is built only when the category is traced.
    /// While `secretFieldActive`, fields that hold what is typed are kept as `<redacted>`.
    public func record(
        category: TraceCategory,
        name: String,
        secretFieldActive: Bool = false,
        fields: @autoclosure () -> [String: String] = [:]
    ) {
        guard config.enabled, config.categories.contains(category) else { return }
        emit(
            category: category.names.joined(separator: ","), name: name,
            fields: TraceRedaction.sanitizeFields(fields(), secretFieldActive: secretFieldActive))
    }

    private func emit(category: String, name: String, fields: [String: String]) {
        eventCount += 1
        let event = TraceEvent(seq: eventCount, timestampMs: nowMs(), category: category, name: name, fields: fields)
        ringBuffer.write(event)
        if config.enableStepCapture { capture(event) }
        if config.enableDebugLogging, config.outputPath == nil, sink == nil {
            writeStandardError(compact(event))
        }
    }

    private func capture(_ event: TraceEvent) {
        guard !truncated, let line = jsonLine(event) else { return }
        let size = line.utf8.count
        if let max = config.maxEvents, capturedCount + 1 > max {
            truncate(.maxEvents)
            return
        }
        if let max = config.maxBytes, capturedBytes + size > max {
            truncate(.maxBytes)
            return
        }
        capturedCount += 1
        capturedBytes += size
        if config.retainInMemory { capturedEvents.append(event) }
        deliver(line)
    }

    /// Stops the capture for `reason`, once, and says so in one line where the capture goes.
    private func truncate(_ reason: TraceTruncationReason) {
        guard !truncated else { return }
        truncated = true
        truncationReason = reason
        let notice = TraceEvent(
            seq: eventCount, timestampMs: nowMs(), category: "trace", name: "trace.truncated",
            fields: ["reason": reason.rawValue, "capturedCount": String(capturedCount),
                     "capturedBytes": String(capturedBytes)])
        if let line = jsonLine(notice) { deliver(line) }
    }

    /// Writes one JSON line to the file and to the sink.
    private func deliver(_ line: String) {
        sink?(line)
        guard config.outputPath != nil else { return }
        writeFile(line)
    }

    private func jsonLine(_ value: some Encodable) -> String? {
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return nil }
        return text + "\n"
    }

    private func compact(_ e: TraceEvent) -> String {
        let fields = e.fields.keys.sorted().map { "\($0)=\(e.fields[$0] ?? "")" }.joined(separator: " ")
        return "[trace \(e.seq) \(e.category)] \(e.name)" + (fields.isEmpty ? "" : " " + fields) + "\n"
    }

    // -----------------------------------------------------------------------------------------
    // The file
    // -----------------------------------------------------------------------------------------

    /// Adds `line` to the file, opening it on the first write: its folders are made, and an
    /// existing file is kept and added to. A failure marks the capture cut, never stops the app.
    private func writeFile(_ line: String) {
        guard !fileFailed, let path = config.outputPath else { return }
        do {
            if file == nil { file = try open(path) }
            try file?.write(contentsOf: Data(line.utf8))
        } catch {
            fileFailed = true
            try? file?.close()
            file = nil
            // The notice reaches the sink only: the file is not written again.
            truncate(.writeFailed)
        }
    }

    private func open(_ path: String) throws -> FileHandle {
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }

    private func writeStandardError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    // -----------------------------------------------------------------------------------------
    // Checks
    // -----------------------------------------------------------------------------------------

    /// Checks a rule. `condition` runs only when tracing and checks are on; when it is false,
    /// the failure is recorded as `fail` records it, and the app goes on.
    public func assert(
        _ condition: @autoclosure () -> Bool,
        kind: TraceFailureKind = .assertion,
        _ message: @autoclosure () -> String,
        fields: @autoclosure () -> [String: String] = [:]
    ) {
        guard config.enabled, config.enableValidation else { return }
        if !condition() { fail(kind: kind, message: message(), fields: fields()) }
    }

    /// Records a broken rule: counts it, keeps it while fewer than `failureCapacity` are kept,
    /// records an `invariant.fail` event in any category, and writes a snapshot for each of the
    /// first `failureCapacity` failures.
    public func fail(kind: TraceFailureKind, message: String, fields: [String: String] = [:]) {
        guard config.enabled else { return }
        failedChecks += 1
        let failure = TraceFailureRecord(kind: kind, seq: eventCount + 1, timestampMs: nowMs(), message: message)
        lastFailure = failure
        let reports = failures.count < Self.failureCapacity
        if reports { failures.append(failure) }
        var eventFields = TraceRedaction.sanitizeFields(fields)
        eventFields["kind"] = kind.rawValue
        eventFields["message"] = failure.message
        emit(category: "invariants", name: "invariant.fail", fields: eventFields)
        if reports { dumpSnapshot(reason: "failure:\(kind.rawValue)") }
    }

    // -----------------------------------------------------------------------------------------
    // Snapshots
    // -----------------------------------------------------------------------------------------

    /// Adds a part of the app whose state every snapshot shows, under `name`. One added again
    /// under the same name replaces the first.
    public func registerStateDumper(name: String, dumper: @escaping @MainActor () -> [String: String]) {
        dumpers[name] = dumper
    }

    public func unregisterStateDumper(name: String) {
        dumpers[name] = nil
    }

    /// The tracer's counts, the state of every part added with `registerStateDumper` and the
    /// latest events, as text. When tracing is on, it is also written as one JSON line where the
    /// capture goes, or to standard error when it goes nowhere.
    @discardableResult
    public func dumpSnapshot(reason: String) -> String {
        var state: [String: [String: String]] = [:]
        for name in dumpers.keys.sorted() {
            state[name] = TraceRedaction.sanitizeFields(dumpers[name]?() ?? [:])
        }
        let stats = [
            "eventCount": String(eventCount), "failedChecks": String(failedChecks), "truncated": String(truncated),
            "truncationReason": truncationReason.rawValue, "capturedCount": String(capturedCount),
            "capturedBytes": String(capturedBytes),
        ]
        var lines = ["silo trace snapshot: \(reason)"]
        lines += stats.keys.sorted().map { "  \($0) = \(stats[$0] ?? "")" }
        if let f = lastFailure {
            lines.append("last failure: \(f.kind.rawValue) at #\(f.seq): \(f.message)")
        } else {
            lines.append("last failure: none")
        }
        for name in state.keys.sorted() {
            lines.append("[\(name)]")
            let values = state[name] ?? [:]
            lines += values.keys.sorted().map { "  \($0) = \(values[$0] ?? "")" }
        }
        lines.append("latest events (\(ringBuffer.count) of \(ringBuffer.capacity)):")
        lines.append(ringBuffer.prettyPrint())
        let report = lines.joined(separator: "\n") + "\n"
        guard config.enabled else { return report }
        if config.outputPath != nil || sink != nil {
            let record = TraceSnapshotRecord(
                record: "snapshot", reason: reason, timestampMs: nowMs(), stats: stats, lastFailure: lastFailure,
                state: state, ring: ringBuffer.ordered())
            if let line = jsonLine(record) { deliverSnapshot(line) }
        } else {
            writeStandardError(report)
        }
        return report
    }

    /// A snapshot counts against the byte bound, not the event bound: a snapshot that would
    /// pass the byte bound stops the capture instead.
    private func deliverSnapshot(_ line: String) {
        guard !truncated else { return }
        let size = line.utf8.count
        if let max = config.maxBytes, capturedBytes + size > max {
            truncate(.maxBytes)
            return
        }
        capturedBytes += size
        deliver(line)
    }

    // -----------------------------------------------------------------------------------------
    // Upkeep
    // -----------------------------------------------------------------------------------------

    /// Writes what the file holds to disk.
    public func flush() {
        try? file?.synchronize()
    }

    /// Clears every count, event and failure, so the tracer starts again. Dumpers and the file
    /// stay; a file that failed is tried again.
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
        fileFailed = false
    }
}
