import Foundation
import SiloClient

@testable import SiloAppCore

/// Builds the values the engine hands out from their JSON, as `libsilo_client` does: the rows of
/// `SiloClient` have no initializer of their own.
enum Wire {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    static func decode<T: Decodable>(_ type: T.Type, _ object: Any) -> T {
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try decoder().decode(T.self, from: data)
        } catch {
            preconditionFailure("Wire: \(T.self) does not decode: \(error)")
        }
    }

    static func event(_ kind: SiloEventKind, _ data: [String: Any]) -> SiloEvent {
        decode(SiloEvent.self, ["kind": kind.rawValue, "data": data])
    }

    static func record(_ seq: UInt64, ends: Bool, _ kind: SiloEventKind, _ data: [String: Any]) -> EventRecord {
        decode(EventRecord.self, ["seq": seq, "ends_input": ends, "event": ["kind": kind.rawValue, "data": data]])
    }

    static func null(_ v: UInt64?) -> Any { v.map { $0 as Any } ?? NSNull() }

    /// The JSON a projection is written in, as `silo_engine_snapshot` writes it.
    static func json(_ p: FakeState) -> [String: Any] {
        [
            "v": 3, "history": p.history, "seq": p.seq,
            "computers": p.computers.map { c in
                [
                    "id": c.id, "name": c.name, "state": c.state.rawValue,
                    "network_mode": c.networkMode.rawValue, "last_checkpoint": null(c.lastCheckpoint),
                    "parent_computer": null(c.parentComputer), "parent_checkpoint": null(c.parentCheckpoint), "op": null(c.op),
                    "hosts": c.hosts,
                ] as [String: Any]
            },
            "secrets": p.secrets.map { ["id": $0.id, "name": $0.name, "hosts": $0.hosts] as [String: Any] },
            "attachments": p.attachments.map { ["secret": $0.secret, "computer": $0.computer, "env_var": $0.envVar] as [String: Any] },
            "links": p.links.map { l in
                [
                    "id": l.id, "computer": l.computer, "url": l.url,
                    "callback_port": l.callbackPort.map { $0 as Any } ?? NSNull(),
                    "requested_awake_ns": l.requestedAwakeNs,
                ] as [String: Any]
            },
            "ports": p.ports.map { o in
                [
                    "id": o.id, "computer": o.computer, "guest_port": o.guestPort, "host_port": o.hostPort,
                    "kind": o.kind.rawValue, "state": o.state.rawValue,
                ] as [String: Any]
            },
            "operations": p.operations.map { o in
                ["id": o.id, "computer": null(o.computer), "kind": o.kind.rawValue] as [String: Any]
            },
        ]
    }

    static func projection(_ p: FakeState) -> SiloProjection {
        decode(SiloProjection.self, json(p))
    }

    static func historyHex(_ generation: UInt64) -> String {
        HistoryId.hex(hi: 0x5110_0000_0000_0000, lo: generation)
    }

    static func historyId(_ hex: String) -> HistoryId {
        guard let id = HistoryId(hex: hex) else { preconditionFailure("not a history: \(hex)") }
        return id
    }

    /// A fixture of `SiloClientTests`: answers of a real `silo-engine`.
    static func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("SiloClientTests/Fixtures").appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    struct Events: Decodable { let events: [EventRecord] }

    static func fixtureEvents(_ name: String) throws -> [EventRecord] {
        try decoder().decode(Events.self, from: fixture(name)).events
    }

    static func fixtureProjection(_ name: String) throws -> SiloProjection {
        try decoder().decode(SiloProjection.self, from: fixture(name))
    }

    /// A line of the record for an engine event, as `engine/src/recorder/recorder.zig` writes it.
    static func recordLine(
        seq: UInt64, history: String, eventSeq: UInt64, computer: UInt64?, timeNs: Int64,
        kind: String, is isText: String = "fact", fields: [String: Any], outside: String? = nil
    ) -> RecordLine {
        var object: [String: Any] = fields
        object["v"] = 1
        object["seq"] = seq
        object["prev"] = String(repeating: "0", count: 64)
        object["time"] = rfc3339(timeNs)
        object["computer"] = computer.map { "c\($0)" } ?? "engine"
        object["source"] = outside.map { ["outside": $0] as [String: Any] }
            ?? ["engine_event": eventSeq, "history": history] as [String: Any]
        object["is"] = isText
        object["kind"] = kind
        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return try RecordLine.decode(line: String(decoding: data, as: UTF8.self))
        } catch {
            preconditionFailure("Wire: record line does not decode: \(error)")
        }
    }

    static func rfc3339(_ ns: Int64) -> String {
        let seconds = ns / 1_000_000_000
        let frac = ns % 1_000_000_000
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(seconds))) + String(format: ".%09lldZ", frac)
    }
}
