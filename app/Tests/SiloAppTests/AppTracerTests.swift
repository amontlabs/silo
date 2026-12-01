import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// The tracer of `AppTracer.swift`: off costs nothing, the environment turns it on, the ring
// keeps the latest events, checks report without stopping, the capture stays within its bounds,
// secrets never reach a field, and the store's trace points never carry a secret's value.

// Random tests use `SplitMix64` of `StoreStateMachineTests.swift`, seeded so a failure runs
// the same way again.

/// A sink that keeps every line the tracer writes.
@MainActor
final class Lines {
    var all: [String] = []
    /// Holds this object: a sink may outlive the caller's reference to it.
    var sink: (String) -> Void { { self.all.append($0) } }
}

/// A clock that goes up one millisecond per read.
@MainActor
final class Ticks {
    var now: Int64 = 1_000
    var clock: () -> Int64 { { self.now += 1; return self.now } }
}

@MainActor
func event(_ seq: UInt64, _ name: String = "e", fields: [String: String] = [:]) -> TraceEvent {
    TraceEvent(seq: seq, timestampMs: Int64(seq), category: "store", name: name, fields: fields)
}

/// A folder of its own under the temporary folder, removed by the caller.
func scratchFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("silo-tracer-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// ---------------------------------------------------------------------------------------------
// Off costs nothing
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppTracerFastPathTests {
    @Test func aDisabledTracerBuildsNoFieldsAndChecksNothing() {
        let tracer = AppTracer(config: .disabled)
        var built = 0
        var checked = 0
        func fields() -> [String: String] { built += 1; return ["a": "b"] }
        func condition() -> Bool { checked += 1; return false }
        func message() -> String { checked += 1; return "m" }
        for category in [TraceCategory.input, .hitTest, .focus, .panel, .store, .invariants] {
            tracer.record(category: category, name: "x", fields: fields())
        }
        tracer.assert(condition(), message())
        tracer.fail(kind: .assertion, message: "ignored")
        #expect(built == 0 && checked == 0)
        #expect(tracer.eventCount == 0 && tracer.failedChecks == 0 && tracer.ringBuffer.count == 0)
        #expect(!tracer.isEnabled)
    }

    @Test func aCategoryNotTracedBuildsNoFields() {
        let tracer = AppTracer(config: TracerConfig(enabled: true, categories: [.input, .focus]))
        var built = 0
        func fields() -> [String: String] { built += 1; return [:] }
        tracer.record(category: .store, name: "x", fields: fields())
        tracer.record(category: .panel, name: "x", fields: fields())
        #expect(built == 0 && tracer.eventCount == 0)
        tracer.record(category: .focus, name: "y", fields: fields())
        #expect(built == 1 && tracer.eventCount == 1)
    }

    @Test func checksOffNeverRunTheCondition() {
        let tracer = AppTracer(config: TracerConfig(enabled: true, categories: .all, enableValidation: false))
        var checked = 0
        func condition() -> Bool { checked += 1; return false }
        tracer.assert(condition(), "never")
        #expect(checked == 0 && tracer.failedChecks == 0)
    }

    @Test func aPassingCheckBuildsNoMessage() {
        let tracer = AppTracer(config: TracerConfig(enabled: true, categories: .all, enableValidation: true))
        var built = 0
        func message() -> String { built += 1; return "m" }
        tracer.assert(true, message())
        #expect(built == 0 && tracer.failedChecks == 0)
    }
}

// ---------------------------------------------------------------------------------------------
// The environment
// ---------------------------------------------------------------------------------------------

@Suite struct TracerConfigEnvironmentTests {
    @Test func offValuesTurnNothingOn() {
        for value in [nil, "", "0", "off", "OFF", "false", "disabled", " off "] {
            var env: [String: String] = ["SILO_TRACE_FILE": "/x/trace.jsonl", "SILO_TRACE_MAX_EVENTS": "5"]
            if let value { env["SILO_TRACE"] = value }
            #expect(TracerConfig.fromEnvironment(env) == .disabled, "\(value ?? "unset")")
        }
    }

    @Test func aFileAloneTurnsNothingOn() {
        let config = TracerConfig.fromEnvironment(["SILO_TRACE_FILE": "/x/trace.jsonl"])
        #expect(config == .disabled && config.outputPath == nil)
    }

    @Test func presets() {
        for value in ["1", "debug", "DEBUG"] {
            #expect(TracerConfig.fromEnvironment(["SILO_TRACE": value]) == .debug, "\(value)")
        }
        for value in ["full", "all", "Full"] {
            #expect(TracerConfig.fromEnvironment(["SILO_TRACE": value]) == .full, "\(value)")
        }
        #expect(TracerConfig.debug.enabled && !TracerConfig.debug.enableStepCapture && TracerConfig.debug.enableDebugLogging)
        #expect(TracerConfig.full.enableStepCapture && TracerConfig.full.enableValidation)
        #expect(TracerConfig.full.categories == .all && !TracerConfig.disabled.enabled)
    }

    @Test func categoryLists() {
        let a = TracerConfig.fromEnvironment(["SILO_TRACE": "input, Focus,panel"])
        #expect(a.enabled && a.categories == [.input, .focus, .panel])
        #expect(a.enableStepCapture && !a.enableValidation && !a.enableDebugLogging)
        let b = TracerConfig.fromEnvironment(["SILO_TRACE": "hittest,invariants,nonsense"])
        #expect(b.categories == [.hitTest, .invariants] && b.enableValidation)
        let c = TracerConfig.fromEnvironment(["SILO_TRACE": "store"])
        #expect(c.categories == .store)
    }

    @Test func unknownTokensTurnNothingOn() {
        for value in ["nonsense", "a,b,c", ",", "inputs", "store-ish"] {
            #expect(TracerConfig.fromEnvironment(["SILO_TRACE": value]) == .disabled, "\(value)")
        }
    }

    @Test func aFileTurnsOnTheCaptureOfAnEnabledTracer() {
        let config = TracerConfig.fromEnvironment(["SILO_TRACE": "debug", "SILO_TRACE_FILE": "/x/t.jsonl"])
        #expect(config.outputPath == "/x/t.jsonl" && config.enableStepCapture)
        let empty = TracerConfig.fromEnvironment(["SILO_TRACE": "debug", "SILO_TRACE_FILE": ""])
        #expect(empty.outputPath == nil && !empty.enableStepCapture)
    }

    @Test func bounds() {
        func config(_ events: String?, _ bytes: String?) -> TracerConfig {
            var env = ["SILO_TRACE": "full"]
            env["SILO_TRACE_MAX_EVENTS"] = events
            env["SILO_TRACE_MAX_BYTES"] = bytes
            return TracerConfig.fromEnvironment(env)
        }
        #expect(config(nil, nil).maxEvents == TracerConfig.defaultMaxEvents)
        #expect(config(nil, nil).maxBytes == TracerConfig.defaultMaxBytes)
        #expect(config("0", "0").maxEvents == nil && config("0", "0").maxBytes == nil)
        #expect(config("none", "NONE").maxEvents == nil && config("none", "NONE").maxBytes == nil)
        #expect(config("42", "4096").maxEvents == 42 && config("42", "4096").maxBytes == 4096)
        for bad in ["-3", "x", "1.5", ""] {
            #expect(config(bad, bad).maxEvents == TracerConfig.defaultMaxEvents, "\(bad)")
            #expect(config(bad, bad).maxBytes == TracerConfig.defaultMaxBytes, "\(bad)")
        }
    }

    @Test func ringSize() {
        func ring(_ value: String) -> Int {
            TracerConfig.fromEnvironment(["SILO_TRACE": "full", "SILO_TRACE_RING": value]).ringBufferCapacity
        }
        #expect(ring("1") == 1 && ring("128") == 128 && ring("4096") == 4096)
        #expect(ring("100000") == 4096)
        #expect(ring("0") == 64 && ring("-5") == 64 && ring("x") == 64)
        #expect(TracerConfig(ringBufferCapacity: 0).ringBufferCapacity == 1)
        #expect(TracerConfig(ringBufferCapacity: 9_999).ringBufferCapacity == 4096)
    }

    @Test func categoryNames() {
        #expect(TraceCategory.all.names == ["input", "hittest", "focus", "panel", "store", "invariants"])
        #expect(TraceCategory.parse("HitTest") == .hitTest && TraceCategory.parse("all") == .all)
        #expect(TraceCategory.parse("nope") == nil)
        #expect(TraceCategory([.store, .input]).names == ["input", "store"])
    }
}

// ---------------------------------------------------------------------------------------------
// The ring
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct TraceRingBufferTests {
    @Test func emptyPartialFullAndWrapped() {
        var ring = TraceRingBuffer(capacity: 3)
        #expect(ring.count == 0 && ring.ordered().isEmpty)
        ring.write(event(1))
        ring.write(event(2))
        #expect(ring.count == 2 && ring.ordered().map(\.seq) == [1, 2])
        ring.write(event(3))
        #expect(ring.count == 3 && ring.ordered().map(\.seq) == [1, 2, 3])
        ring.write(event(4))
        ring.write(event(5))
        #expect(ring.count == 3 && ring.ordered().map(\.seq) == [3, 4, 5])
        ring.clear()
        #expect(ring.count == 0 && ring.ordered().isEmpty)
        ring.write(event(6))
        #expect(ring.ordered().map(\.seq) == [6])
        #expect(TraceRingBuffer(capacity: 0).capacity == 1)
    }

    /// Model-based: random writes and clears, checked against a plain array after every step.
    @Test(arguments: [1, 7, 42, 1_234, 99_991] as [UInt64])
    func matchesAReferenceModel(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let capacity = Int(rng.next() % 9) + 1
        var ring = TraceRingBuffer(capacity: capacity)
        var model: [TraceEvent] = []
        var seq: UInt64 = 0
        for step in 0..<2_000 {
            if rng.next() % 50 == 0 {
                ring.clear()
                model.removeAll()
            } else {
                seq += 1
                let e = event(seq, "e\(rng.next() % 5)", fields: ["k": String(rng.next() % 100)])
                ring.write(e)
                model.append(e)
                if model.count > capacity { model.removeFirst() }
            }
            #expect(ring.count == model.count, "seed \(seed) step \(step)")
            #expect(ring.ordered() == model, "seed \(seed) step \(step)")
            if ring.ordered() != model { return }
        }
    }

    @Test func prettyPrintIsOrderedPlainTextWithSortedFields() {
        var ring = TraceRingBuffer(capacity: 2)
        #expect(ring.prettyPrint() == "(no trace events)")
        ring.write(event(1, "first"))
        ring.write(event(2, "second", fields: ["zeta": "1", "alpha": "2"]))
        ring.write(event(3, "third"))
        let text = ring.prettyPrint()
        #expect(!text.contains("\u{1B}"))
        #expect(!text.contains("first"))
        guard let second = text.range(of: "second"), let third = text.range(of: "third") else {
            Issue.record("missing events: \(text)")
            return
        }
        #expect(second.lowerBound < third.lowerBound)
        #expect(text.contains("alpha=2 zeta=1"))
    }
}

// ---------------------------------------------------------------------------------------------
// Checks
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppTracerFailureTests {
    func tracer(_ lines: Lines, ring: Int = 64) -> AppTracer {
        AppTracer(
            config: TracerConfig(
                enabled: true, categories: .all, enableValidation: true, enableStepCapture: true,
                ringBufferCapacity: ring, retainInMemory: true),
            sink: lines.sink, nowMs: Ticks().clock)
    }

    @Test func aFailedCheckIsRecordedAndTheAppGoesOn() throws {
        let lines = Lines()
        let t = tracer(lines)
        t.record(category: .focus, name: "focus.moved", fields: ["to": "sidebar"])
        let state = Counter()
        state.count = 1
        t.registerStateDumper(name: "panel") { ["open": "true", "count": String(state.count)] }
        state.count = 2
        t.assert(1 + 1 == 3, kind: .orphanedFirstResponder, "focus left nowhere", fields: ["window": "main"])
        #expect(t.failedChecks == 1)
        #expect(t.failures.count == 1)
        #expect(t.lastFailure?.kind == .orphanedFirstResponder)
        #expect(t.lastFailure?.message == "focus left nowhere")
        #expect(t.lastFailure?.seq == 2)
        let fail = t.ringBuffer.ordered().last
        #expect(fail?.name == "invariant.fail" && fail?.category == "invariants")
        #expect(fail?.fields["kind"] == "orphanedFirstResponder" && fail?.fields["window"] == "main")
        // A snapshot follows the failure, with the dumper's state and the latest events.
        let snapshotLine = try #require(lines.all.last)
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(snapshotLine.utf8)) as? [String: Any])
        #expect(object["record"] as? String == "snapshot")
        #expect(object["reason"] as? String == "failure:orphanedFirstResponder")
        let state2 = (object["state"] as? [String: [String: String]])?["panel"]
        #expect(state2 == ["open": "true", "count": "2"])
        #expect((object["ring"] as? [Any])?.count == 2)
    }

    @Test func aCheckIsNotLimitedToTracedCategories() {
        let t = AppTracer(
            config: TracerConfig(enabled: true, categories: [.input], enableValidation: true), sink: Lines().sink)
        t.assert(false, kind: .keyWindowLost, "lost")
        #expect(t.failedChecks == 1 && t.ringBuffer.ordered().last?.name == "invariant.fail")
    }

    @Test func messagesAreBoundedOnAScalar() {
        let short = TraceFailureRecord(kind: .assertion, seq: 1, timestampMs: 0, message: "ok")
        #expect(short.message == "ok")
        // 'é' is two bytes: 300 of them are 600, cut to 256 of them, 512 bytes.
        let accents = TraceFailureRecord(kind: .assertion, seq: 1, timestampMs: 0, message: String(repeating: "é", count: 300))
        #expect(accents.message.utf8.count == 512 && accents.message == String(repeating: "é", count: 256))
        // One byte then 4-byte scalars: the cut falls inside a scalar and backs off to 509.
        let emoji = TraceFailureRecord(kind: .assertion, seq: 1, timestampMs: 0, message: "a" + String(repeating: "😀", count: 200))
        #expect(emoji.message.utf8.count == 509)
        #expect(emoji.message.unicodeScalars.allSatisfy { $0 == "a" || $0 == "😀" })
        // Random texts of mixed widths stay within the bound and are a prefix of the original.
        var rng = SplitMix64(seed: 5)
        let alphabet: [Character] = ["a", "é", "€", "😀", "z"]
        for _ in 0..<200 {
            let text = String((0..<Int(rng.next() % 400)).map { _ in alphabet[Int(rng.next() % 5)] })
            let bounded = TraceFailureRecord(kind: .assertion, seq: 0, timestampMs: 0, message: text).message
            #expect(bounded.utf8.count <= TraceFailureRecord.maxMessageBytes)
            #expect(text.hasPrefix(bounded))
            if text.utf8.count <= TraceFailureRecord.maxMessageBytes { #expect(bounded == text) }
        }
    }

    @Test func failuresAreCappedAndCountedPastTheCap() {
        let lines = Lines()
        let t = AppTracer(config: TracerConfig(enabled: true, categories: .all, enableValidation: true), sink: lines.sink)
        for i in 0..<300 { t.fail(kind: .staleOverlayHit, message: "hit \(i)") }
        #expect(t.failedChecks == 300)
        #expect(t.failures.count == AppTracer.failureCapacity)
        #expect(t.failures.last?.message == "hit 255")
        #expect(t.lastFailure?.message == "hit 299")
        // One snapshot for each failure kept, and none after.
        #expect(lines.all.count == AppTracer.failureCapacity)
    }

    @Test func aSnapshotShowsCountsDumpersInOrderAndTheRing() {
        let t = AppTracer(config: TracerConfig(enabled: true, categories: .all), sink: Lines().sink)
        t.registerStateDumper(name: "zeta") { ["a": "1"] }
        t.registerStateDumper(name: "alpha") { ["password": "hunter2", "b": "2"] }
        t.registerStateDumper(name: "gone") { ["x": "y"] }
        t.unregisterStateDumper(name: "gone")
        t.record(category: .panel, name: "panel.open", fields: ["panel": "secrets"])
        let report = t.dumpSnapshot(reason: "signal")
        #expect(report.contains("silo trace snapshot: signal"))
        #expect(report.contains("eventCount = 1"))
        #expect(report.contains("panel.open"))
        #expect(!report.contains("[gone]"))
        #expect(!report.contains("hunter2"))
        guard let alpha = report.range(of: "[alpha]"), let zeta = report.range(of: "[zeta]") else {
            Issue.record("dumpers missing: \(report)")
            return
        }
        #expect(alpha.lowerBound < zeta.lowerBound)
    }

    @Test func resetClearsEverything() {
        let t = tracer(Lines())
        t.record(category: .input, name: "key")
        t.fail(kind: .assertion, message: "x")
        t.reset()
        #expect(t.eventCount == 0 && t.failedChecks == 0 && t.failures.isEmpty && t.lastFailure == nil)
        #expect(t.ringBuffer.count == 0 && t.capturedEvents.isEmpty && t.capturedCount == 0 && t.capturedBytes == 0)
        #expect(!t.truncated && t.truncationReason == .none)
    }
}

// ---------------------------------------------------------------------------------------------
// The capture
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppTracerCaptureTests {
    @Test func theEventBoundStopsTheCaptureOnceAndTheAppGoesOn() {
        let lines = Lines()
        let t = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableStepCapture: true, maxEvents: 3, retainInMemory: true),
            sink: lines.sink)
        for i in 0..<10 { t.record(category: .input, name: "key", fields: ["n": String(i)]) }
        #expect(t.capturedCount == 3 && t.capturedEvents.count == 3)
        #expect(t.truncated && t.truncationReason == .maxEvents)
        #expect(t.eventCount == 10)
        #expect(t.ringBuffer.ordered().last?.fields["n"] == "9")
        // Three events and one notice.
        #expect(lines.all.count == 4)
        #expect(lines.all.last?.contains("trace.truncated") == true)
    }

    @Test func theByteBoundStopsTheCapture() {
        let lines = Lines()
        let t = AppTracer(
            config: TracerConfig(
                enabled: true, categories: .all, enableStepCapture: true, maxEvents: nil, maxBytes: 400, retainInMemory: true),
            sink: lines.sink)
        for _ in 0..<20 { t.record(category: .panel, name: "panel", fields: ["pad": String(repeating: "x", count: 50)]) }
        #expect(t.truncated && t.truncationReason == .maxBytes)
        #expect(t.capturedBytes <= 400 && t.capturedCount > 0 && t.capturedCount < 20)
        #expect(t.capturedEvents.count == t.capturedCount)
        #expect(lines.all.dropLast().map(\.utf8.count).reduce(0, +) == t.capturedBytes)
    }

    @Test func withoutRetainingNothingStaysInMemory() {
        let t = AppTracer(config: TracerConfig(enabled: true, categories: .all, enableStepCapture: true), sink: Lines().sink)
        for _ in 0..<5 { t.record(category: .input, name: "key") }
        #expect(t.capturedCount == 5 && t.capturedEvents.isEmpty)
    }

    /// Model-based: random events, of random categories and sizes, against a model of the budget,
    /// checked after every step.
    @Test(arguments: [3, 17, 2_024] as [UInt64])
    func theBudgetMatchesAReferenceModel(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let maxEvents: Int? = rng.next() % 3 == 0 ? nil : Int(rng.next() % 60) + 1
        let maxBytes: Int? = rng.next() % 3 == 0 ? nil : Int(rng.next() % 6_000) + 100
        let traced: TraceCategory = [.input, .store, .panel]
        let lines = Lines()
        let t = AppTracer(
            config: TracerConfig(
                enabled: true, categories: traced, enableStepCapture: true, ringBufferCapacity: 8, maxEvents: maxEvents,
                maxBytes: maxBytes, retainInMemory: true),
            sink: lines.sink, nowMs: { 7 })
        let all: [TraceCategory] = [.input, .hitTest, .focus, .panel, .store, .invariants]
        var model = (count: 0, bytes: 0, events: 0 as UInt64, reason: TraceTruncationReason.none)
        for step in 0..<300 {
            let category = all[Int(rng.next() % 6)]
            let fields = ["pad": String(repeating: "y", count: Int(rng.next() % 80))]
            t.record(category: category, name: "step", fields: fields)
            if traced.contains(category) {
                model.events += 1
                let e = TraceEvent(seq: model.events, timestampMs: 7, category: category.names[0], name: "step", fields: fields)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let size = ((try? encoder.encode(e)).map { $0.count } ?? 0) + 1
                if model.reason == .none {
                    if let m = maxEvents, model.count + 1 > m {
                        model.reason = .maxEvents
                    } else if let m = maxBytes, model.bytes + size > m {
                        model.reason = .maxBytes
                    } else {
                        model.count += 1
                        model.bytes += size
                    }
                }
            }
            #expect(t.eventCount == model.events, "seed \(seed) step \(step)")
            #expect(t.capturedCount == model.count && t.capturedBytes == model.bytes, "seed \(seed) step \(step)")
            #expect(t.truncationReason == model.reason && t.truncated == (model.reason != .none), "seed \(seed) step \(step)")
            #expect(t.capturedEvents.count == model.count)
            #expect(t.ringBuffer.count == min(Int(model.events), 8))
            if let m = maxEvents { #expect(t.capturedCount <= m) }
            if let m = maxBytes { #expect(t.capturedBytes <= m) }
        }
        // Every line is JSON, and at most one says the capture stopped.
        #expect(lines.all.filter { $0.contains("trace.truncated") }.count == (model.reason == .none ? 0 : 1))
        for line in lines.all {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil)
        }
    }

    @Test func theFileGetsOneJSONObjectPerLine() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("nested/deeper/trace.jsonl").path
        let t = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableStepCapture: true, maxEvents: 4, outputPath: path))
        for i in 0..<6 { t.record(category: .hitTest, name: "hit", fields: ["x": String(i), "path": "a/b"]) }
        t.flush()
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 5)
        for line in lines {
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(object != nil)
        }
        #expect(lines.first?.hasPrefix(#"{"category":"hittest","fields":{"path":"a/b","x":"0"},"name":"hit","seq":1,"#) == true)
        #expect(lines.last?.contains("trace.truncated") == true)
        #expect(t.truncationReason == .maxEvents && t.capturedEvents.isEmpty)
    }

    @Test func anUnwritableFileMarksTheCaptureAndTheAppGoesOn() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A regular file where a folder would have to be.
        let blocker = folder.appendingPathComponent("plain")
        try Data("x".utf8).write(to: blocker)
        let lines = Lines()
        let t = AppTracer(
            config: TracerConfig(
                enabled: true, categories: .all, enableStepCapture: true,
                outputPath: blocker.appendingPathComponent("trace.jsonl").path),
            sink: lines.sink)
        for _ in 0..<3 { t.record(category: .store, name: "x") }
        #expect(t.truncated && t.truncationReason == .writeFailed)
        #expect(t.eventCount == 3 && t.ringBuffer.count == 3)
        #expect(lines.all.filter { $0.contains("trace.truncated") }.count == 1)
    }
}

// ---------------------------------------------------------------------------------------------
// Secrets
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct TraceRedactionTests {
    @Test func sensitiveNamesAreAlwaysRedacted() {
        let fields = [
            "secret_value": "a", "SecretValue": "b", "userPassword": "c", "accessToken": "d", "Authorization": "e",
            "cookie": "f", "credentials": "g", "private_key": "h", "privateKey": "i", "api_key": "j", "apiKey": "k",
            "raw_chars": "l", "typed_text": "m",
            "secretName": "github", "secretId": "4", "keyName": "escape", "computer": "1",
        ]
        let out = TraceRedaction.sanitizeFields(fields)
        for key in ["secret_value", "SecretValue", "userPassword", "accessToken", "Authorization", "cookie", "credentials",
                    "private_key", "privateKey", "api_key", "apiKey", "raw_chars", "typed_text"] {
            #expect(out[key] == TraceRedaction.redactedToken, "\(key)")
        }
        #expect(out["secretName"] == "github" && out["secretId"] == "4" && out["keyName"] == "escape")
        #expect(out["computer"] == "1")
    }

    @Test func typedFieldsAreRedactedOnlyWhileASecretFieldIsActive() {
        let fields = ["characters": "p4ss", "chars": "q", "text": "r", "value": "s", "input": "t", "clipboard": "u",
                      "keyName": "return", "secretName": "github"]
        let plain = TraceRedaction.sanitizeFields(fields)
        #expect(plain == fields)
        let secret = TraceRedaction.sanitizeFields(fields, secretFieldActive: true)
        for key in ["characters", "chars", "text", "value", "input", "clipboard"] {
            #expect(secret[key] == TraceRedaction.redactedToken, "\(key)")
        }
        #expect(secret["keyName"] == "return" && secret["secretName"] == "github")
    }

    @Test func theTracerRedactsBeforeKeepingAnything() {
        let lines = Lines()
        let t = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableStepCapture: true, retainInMemory: true),
            sink: lines.sink)
        t.record(category: .input, name: "key.down", secretFieldActive: true,
                 fields: ["characters": "hunter2", "keyName": "tab"])
        t.record(category: .input, name: "paste", fields: ["token": "hunter2"])
        t.fail(kind: .secretRedactionViolation, message: "check", fields: ["password": "hunter2"])
        #expect(!lines.all.joined().contains("hunter2"))
        #expect(!t.ringBuffer.prettyPrint().contains("hunter2"))
        #expect(!t.capturedEvents.contains { $0.fields.values.contains("hunter2") })
        #expect(t.ringBuffer.ordered().first?.fields["keyName"] == "tab")
    }
}

// ---------------------------------------------------------------------------------------------
// The store's trace points
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct StoreTracingTests {
    func until(_ what: String, _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !condition() {
            if clock.now > deadline { throw TimedOut(description: what) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func theStoreTracesItsChangesAndNeverASecretsValue() async throws {
        let planted = "PLANTED-zq81-value"
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("trace.jsonl").path
        let lines = Lines()
        let tracer = AppTracer(
            config: TracerConfig(
                enabled: true, categories: .all, enableValidation: true, enableStepCapture: true, outputPath: path,
                retainInMemory: true),
            sink: lines.sink)
        let engine = FakeEngine()
        let store = SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try engine.connect() },
            followTimeoutMs: 25, reconnectBackoff: ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)),
            tracer: tracer)
        store.start()
        try await until("live") { store.connectionState == .live && store.projection == engine.currentProjection }

        let value = SecretBytes(copying: Array(planted.utf8))
        await store.perform(.addSecret(name: "github", allowedHosts: ["api.github.com"], value: value))
        #expect(value.isWiped)
        await store.perform(.setUpComputer(name: "dev-box", networkMode: .open))
        try await until("computer") { store.projection?.computers.isEmpty == false }
        store.overviewMode = .history
        if let c = store.projection?.computers.first?.id { store.openComputer(c) }
        tracer.dumpSnapshot(reason: "test")
        await store.stop()
        tracer.flush()

        let names = Set(tracer.capturedEvents.map(\.name))
        for name in ["store.connection", "store.epoch", "store.projection", "store.action.start", "store.action.answer",
                     "store.overviewMode", "store.activeView"] {
            #expect(names.contains(name), "\(name) not traced: \(names.sorted())")
        }
        #expect(tracer.capturedEvents.allSatisfy { $0.category == "store" })
        let starts = tracer.capturedEvents.filter { $0.name == "store.action.start" }
        #expect(starts.map { $0.fields["kind"] } == ["addSecret", "setup"])
        let states = tracer.capturedEvents.filter { $0.name == "store.connection" }.compactMap { $0.fields["state"] }
        #expect(states.contains("live") && states.last == "disconnected")
        // The snapshot has the store's state.
        let snapshot = lines.all.last { $0.contains(#""record":"snapshot""#) }
        #expect(snapshot?.contains(#""overviewMode":"history""#) == true)
        #expect(snapshot?.contains(#""secrets":"1""#) == true)

        // Nowhere the tracer writes holds the value.
        let file = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!file.isEmpty)
        for text in [file, lines.all.joined(), tracer.ringBuffer.prettyPrint(), tracer.dumpSnapshot(reason: "after")] {
            #expect(!text.contains(planted))
            #expect(!text.contains("PLANTED"))
        }
        for e in tracer.capturedEvents {
            #expect(!e.fields.values.contains { $0.contains("PLANTED") })
        }
        #expect(tracer.failedChecks == 0)
    }

    @Test func aStoreWithoutATracerOrWithAnOffOneTracesNothing() async throws {
        let off = AppTracer(config: .disabled)
        let engine = FakeEngine()
        let store = SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try engine.connect() },
            followTimeoutMs: 25, tracer: off)
        store.start()
        try await until("live") { store.connectionState == .live }
        store.overviewMode = .history
        await store.stop()
        #expect(off.eventCount == 0)
        #expect(!off.dumpSnapshot(reason: "x").contains("[store]"))
    }
}
