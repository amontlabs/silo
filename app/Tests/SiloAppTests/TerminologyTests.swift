import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// Every text the app shows uses Silo's words: none of the words `plan/words.json` lists under
// `not`, and none of those `guides/writing.md` says not to write.

@Suite struct TerminologyTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// `guides/writing.md`, "What not to say".
    static let writingGuideBans = [
        "operating system for agents", "sandbox", "safe", "secure", "proven", "observability", "dashboard",
        "monitoring",
    ]

    struct Word: Decodable {
        let word: String
        let not: [String]?
    }

    static func banned() throws -> [String] {
        let data = try Data(contentsOf: repository.appendingPathComponent("plan/words.json"))
        let words = try JSONDecoder().decode([Word].self, from: data)
        return words.flatMap { $0.not ?? [] } + writingGuideBans
    }

    /// The banned words found in `text`, as whole words, in any case.
    static func offending(_ text: String, _ banned: [String]) -> [String] {
        Set(banned.filter { word in
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }).sorted()
    }

    /// Every text the store and the client can put in front of a person.
    @MainActor
    static func userFacingTexts() -> [String] {
        var texts: [String] = []
        texts += SiloErrorCode.allCases.map(\.userMessage) + [SiloErrorCode.unknown(77).userMessage]
        texts += [SiloError.decodingFailed("x").userMessage, SiloError.unsupportedVersion(9).userMessage]
        texts += ResyncReason.allCases.map(\.userMessage)
        texts += [ConnectionState.syncing, .live, .disconnected(lastError: nil)].map(\.userMessage)
        texts += UserText.all
        for kind in EpistemicKind.allCases {
            let spec = EpistemicVisualSpec.of(kind)
            texts += [spec.accessibilityPrefix, spec.badgeText].compactMap { $0 }
        }
        texts += ComputerLens.allCases.map(\.title) + OverviewMode.allCases.map(\.title)
        texts += HistoryCategory.allCases.map(\.title)
        texts += [ReceiptSpan(endingAt: 4).spanText, ReceiptSpan(from: 2, to: 4).spanText]
        texts += [
            HistoryRevertAction.restoreCheckpoint(computer: 1, checkpoint: 2), .revokeHost(computer: 1, host: "a.example"),
            .setNetworkMode(computer: 1, mode: .open), .detachSecret(secret: 1, computer: 1),
        ].map(\.title)
        texts += sampleHistory().map(\.title)
        return texts
    }

    /// One History entry for every engine event that makes one.
    static func sampleHistory() -> [HistoryEntry] {
        let h = Wire.historyHex(1)
        var seq: UInt64 = 0
        func r(_ kind: SiloEventKind, _ data: [String: Any]) -> EventRecord {
            seq += 1
            return Wire.record(seq, ends: true, kind, data)
        }
        let events = [
            r(.computerAdded, ["computer": 1, "name": "dev-box", "role": "main", "state": "setting_up", "network_mode": "open", "parent_checkpoint": NSNull(), "op": NSNull()]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "paused"]),
            r(.computerState, ["computer": 1, "state": "resuming"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 3, "parent": NSNull()]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 2, "parent": 3]),
            r(.computerAdded, ["computer": 2, "name": "try-bun", "role": "fork", "state": "setting_up", "network_mode": "open", "parent_checkpoint": 3, "op": NSNull()]),
            r(.networkMode, ["computer": 1, "mode": "closed"]),
            r(.hostAllowed, ["computer": 1, "host": "api.github.com"]),
            r(.hostRevoked, ["computer": 1, "host": "api.github.com"]),
            r(.secretAdded, ["secret": 4, "name": "github"]),
            r(.secretAttached, ["secret": 4, "computer": 1, "env_var": "GITHUB_TOKEN"]),
            r(.secretDetached, ["secret": 4, "computer": 1]),
            r(.secretDeleted, ["secret": 4]),
            r(.linkResolved, ["link": 5, "outcome": "approved"]),
            r(.linkResolved, ["link": 5, "outcome": "denied"]),
            r(.linkResolved, ["link": 5, "outcome": "expired"]),
            r(.portOpening, ["id": 6, "computer": 1, "guest_port": 3000, "host_port": 41000, "kind": "forward", "state": "opening"]),
            r(.portClosed, ["port": 6]),
            r(.portClosed, ["port": 7]),
            r(.computerDropped, ["computer": 2]),
        ]
        return HistoryBuilder.build(
            recordLines: [], liveEvents: events, projection: ClientProjection(history: h, seq: seq), names: [:])
    }

    @Test @MainActor func everyTextUsesSilosWords() throws {
        let banned = try Self.banned()
        #expect(banned.contains("label") && banned.contains("sandbox"))
        let texts = Self.userFacingTexts()
        #expect(texts.count > 100)
        for text in texts {
            let found = Self.offending(text, banned)
            #expect(found.isEmpty, "\"\(text)\" uses \(found)")
        }
        // Every kind of History entry the sample names is there.
        #expect(Set(Self.sampleHistory().map(\.category)) == Set(HistoryCategory.allCases))
    }

    /// Every string written in `SiloAppCore`'s source, whether or not a test above reaches it.
    @Test func noSourceTextOfTheStoreUsesABannedWord() throws {
        let banned = try Self.banned()
        let folder = Self.repository.appendingPathComponent("app/Sources/SiloAppCore")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\\n]|\\.)*""#)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in literal.matches(in: source, range: range) {
                guard let r = Range(match.range, in: source) else { continue }
                let text = String(source[r])
                let found = Self.offending(text, banned)
                #expect(found.isEmpty, "\(file.lastPathComponent): \(text) uses \(found)")
            }
        }
    }

    @Test func theCheckFindsAPlantedWord() throws {
        let banned = try Self.banned()
        #expect(Self.offending("Open the sandbox door", banned) == ["door", "sandbox"])
        #expect(Self.offending("A label on the line", banned) == ["label"])
        #expect(Self.offending("Unsafe is not the word safe", banned) == ["safe"])
        #expect(Self.offending("Labelled", banned).isEmpty)
    }
}
