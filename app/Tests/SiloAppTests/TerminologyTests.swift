import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// Every text the app shows uses Silo's words: none of the words `plan/words.json` lists under
// `not`, and none of those `guides/writing.md` says not to write.

@Suite struct TerminologyTests {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Word: Decodable {
        let word: String
        let not: [String]?
    }

    /// The words of `plan/words.json`'s `not` lists, and those `guides/writing.md` says not to
    /// write under "What not to say", as both files have them now.
    static func banned() throws -> [String] {
        let data = try Data(contentsOf: repository.appendingPathComponent("plan/words.json"))
        let words = try JSONDecoder().decode([Word].self, from: data)
        let guide = try String(contentsOf: repository.appendingPathComponent("guides/writing.md"), encoding: .utf8)
        return Array(Set(words.flatMap { $0.not ?? [] } + writingGuideBans(guide))).sorted()
    }

    /// The quoted words of the bullets of "## What not to say": `- **"Safe", "secure".**`.
    static func writingGuideBans(_ guide: String) -> [String] {
        guard let start = guide.range(of: "## What not to say") else { return [] }
        let section = guide[start.upperBound...].prefix { _ in true }
        let end = section.range(of: "\n## ").map { section[..<$0.lowerBound] } ?? section
        var found: [String] = []
        let quoted = try? NSRegularExpression(pattern: #""([^"]+)""#)
        for line in end.split(separator: "\n") where line.hasPrefix("- **") {
            let bold = line.dropFirst(4).prefix { $0 != "*" }
            let text = String(bold)
            for m in quoted?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                var word = text[r].lowercased()
                while word.last == "." || word.last == "," { word.removeLast() }
                found.append(word)
            }
        }
        return found
    }

    /// The banned words found in `text`, in any case, with their usual endings: "labels",
    /// "labelled", "watching", "safely", "security", "sandboxes".
    static func offending(_ text: String, _ banned: [String]) -> [String] {
        Set(banned.filter { word in
            var stems = [NSRegularExpression.escapedPattern(for: word)]
            if word.hasSuffix("e") { stems.append(NSRegularExpression.escapedPattern(for: String(word.dropLast()))) }
            let endings = "(s|es|d|ed|led|ing|ling|ly|ely|ity|ty|y|er|ers)?"
            let pattern = "\\b(" + stems.joined(separator: "|") + ")" + endings + "\\b"
            return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }).sorted()
    }

    /// Every text the store and the client can put in front of a person.
    @MainActor
    static func userFacingTexts() -> [String] {
        var texts: [String] = []
        texts += SiloErrorCode.allCases.map(\.userMessage) + [SiloErrorCode(rawCode: 77).userMessage]
        texts += [SiloError.decodingFailed("x").userMessage, SiloError.unsupportedVersion(9).userMessage]
        texts += ResyncReason.allCases.map(\.userMessage)
        texts += [ConnectionState.syncing, .live, .disconnected(lastError: nil)].map(\.userMessage)
        texts += UserText.all
        texts += UserAction.Kind.allCases.flatMap { [$0.title, $0.progressText] + [$0.consequence].compactMap { $0 } }
        texts += [ActionEnd.unknown, .refused(.failed(.handleClosed, message: "")), .failed(.driverFailed)].compactMap(\.text)
        for kind in EpistemicKind.allCases {
            let spec = EpistemicVisualSpec.of(kind)
            texts += [spec.accessibilityPrefix, spec.badgeText].compactMap { $0 }
        }
        texts += ComputerLens.allCases.map(\.title) + OverviewMode.allCases.map(\.title)
        texts += HistoryCategory.allCases.map(\.title)
        texts += [ReceiptSpan(endingAt: 4).spanText, ReceiptSpan(from: 2, to: 4).spanText]
        let calls: [HistoryRevertAction.Call] = [
            .restoreCheckpoint(computer: 1, checkpoint: 2), .revokeHost(computer: 1, host: "a.example"),
            .setNetworkMode(computer: 1, mode: .open), .detachSecret(secret: 1, computer: 1),
        ]
        texts += calls.map { HistoryRevertAction(history: Wire.historyHex(1), call: $0).title }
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
            r(.computerAdded, ["computer": 1, "name": "dev-box", "state": "setting_up", "network_mode": "open", "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull()]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "paused"]),
            r(.computerState, ["computer": 1, "state": "resuming"]),
            r(.computerState, ["computer": 1, "state": "running"]),
            r(.computerState, ["computer": 1, "state": "stopped"]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 3, "parent": NSNull(), "taken": true, "label": NSNull()]),
            r(.computerCheckpoint, ["computer": 1, "checkpoint": 2, "parent": 3, "taken": false, "label": NSNull()]),
            r(.computerAdded, ["computer": 2, "name": "try-bun", "state": "setting_up", "network_mode": "open", "parent_computer": 1, "parent_checkpoint": 3, "op": NSNull()]),
            r(.networkMode, ["computer": 1, "mode": "closed"]),
            r(.hostAllowed, ["computer": 1, "host": "api.github.com"]),
            r(.hostRevoked, ["computer": 1, "host": "api.github.com"]),
            r(.secretAdded, ["secret": 4, "name": "github"]),
            r(.secretAttached, ["secret": 4, "computer": 1, "env_var": "GITHUB_TOKEN"]),
            r(.secretDetached, ["secret": 4, "computer": 1]),
            r(.secretDeleted, ["secret": 4]),
            r(.linkResolved, ["link": 5, "outcome": "approved", "computer": 1]),
            r(.linkResolved, ["link": 5, "outcome": "denied", "computer": 1]),
            r(.linkResolved, ["link": 5, "outcome": "expired", "computer": 1]),
            r(.portOpening, ["id": 6, "computer": 1, "guest_port": 3000, "host_port": 41000, "kind": "forward", "state": "opening"]),
            r(.portClosed, ["port": 6, "computer": 1]),
            r(.portClosed, ["port": 7, "computer": 1]),
            r(.computerDropped, ["computer": 2]),
        ]
        return HistoryBuilder.build(
            recordItems: [], liveEvents: events, projection: Wire.projection(FakeState(history: h, seq: seq)), names: [:])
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

    /// The Swift files under `folder` of the repository, in every folder below it.
    static func swiftFiles(under folder: String) throws -> [URL] {
        let root = repository.appendingPathComponent(folder)
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path])
        }
        var files: [URL] = []
        for case let url as URL in walk where url.pathExtension == "swift" {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { files.append(url) }
        }
        return files
    }

    /// Every string written in the source of the store and of the app, whether or not a test
    /// above reaches it.
    @Test func noSourceTextOfTheAppUsesABannedWord() throws {
        let banned = try Self.banned()
        var files: [URL] = []
        for folder in ["app/Sources/SiloAppCore", "app/Sources/SiloAppUI", "app/Sources/SiloApp"] {
            files += try Self.swiftFiles(under: folder)
        }
        #expect(files.contains { $0.lastPathComponent == "SiloStore.swift" })
        #expect(files.contains { $0.lastPathComponent == "SiloAppMain.swift" })
        #expect(files.contains { $0.lastPathComponent == "SiloAppRoot.swift" })
        // Files in folders below `SiloAppUI`, such as `DesignSystem`, are read too.
        let ui = Self.repository.appendingPathComponent("app/Sources/SiloAppUI").standardizedFileURL.path
        #expect(files.contains {
            $0.deletingLastPathComponent().standardizedFileURL.path == ui + "/DesignSystem"
        })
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

    @Test func theBansAreReadFromBothFiles() throws {
        let banned = try Self.banned()
        for word in ["label", "door", "wall", "hook", "watch", "judge", "reversible", "sandbox", "safe", "secure",
                     "proven", "observability", "dashboard", "monitoring", "operating system for agents"] {
            #expect(banned.contains(word), "\(word) is not read")
        }
    }

    @Test func theCheckFindsAPlantedWordInAnyForm() throws {
        let banned = try Self.banned()
        #expect(Self.offending("Open the sandbox door", banned) == ["door", "sandbox"])
        let forms = [
            "sandboxes": "sandbox", "labels": "label", "labelled": "label", "hooks": "hook", "doors": "door",
            "walls": "wall", "dashboards": "dashboard", "watching": "watch", "safely": "safe", "security": "secure",
            "judged": "judge",
        ]
        for (form, word) in forms {
            #expect(Self.offending("A text with \(form) in it", banned) == [word], "\(form)")
        }
        #expect(Self.offending("Unsafe is not the same word", banned).isEmpty)
        #expect(Self.offending("Wallet and doorstep", banned).isEmpty)
    }
}
