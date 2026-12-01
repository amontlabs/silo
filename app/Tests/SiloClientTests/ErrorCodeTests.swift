import Foundation
import Testing

@testable import SiloClient

@Suite struct ErrorCodeTests {
    @Test func everyCodeOfTheHeaderHasItsNumberAndName() {
        let header = headerErrorCodes()
        #expect(header.count == 42)
        #expect(SiloErrorCode.allCases.count == 42)
        for (name, raw) in header {
            let code = SiloErrorCode(rawCode: raw)
            #expect(code.rawCode == raw, "\(name)")
            #expect(code.engineName == name, "\(name)")
            #expect(SiloErrorCode(engineName: name) == code, "\(name)")
            if case .unknown = code { Issue.record("\(name) (\(raw)) has no case") }
        }
        // No two codes share a number or a name.
        #expect(Set(SiloErrorCode.allCases.map(\.rawCode)).count == 42)
        #expect(Set(SiloErrorCode.allCases.compactMap(\.engineName)).count == 42)
    }

    @Test func theEngineOwnsOneTo34AndTheClient1001To1010() {
        for code in SiloErrorCode.allCases {
            #expect(code.isEngineCode == (code.rawCode <= 34))
        }
        // 13 and 18 named failures of protocol v1 that v2 dropped: they name nothing, so no
        // number ever names two failures.
        #expect(SiloErrorCode.allCases.filter(\.isEngineCode).count == 32)
        #expect(SiloErrorCode(rawCode: 13) == .unknown(13))
        #expect(SiloErrorCode(rawCode: 18) == .unknown(18))
        #expect(SiloErrorCode(engineName: "already_set_up") == nil)
        #expect(SiloErrorCode(engineName: "cannot_drop_main") == nil)
    }

    @Test func aNumberThisBuildDoesNotNameIsKept() {
        #expect(SiloErrorCode(rawCode: 0) == .unknown(0))
        #expect(SiloErrorCode(rawCode: 35) == .unknown(35))
        #expect(SiloErrorCode(rawCode: 1011) == .unknown(1011))
        #expect(SiloErrorCode.unknown(77).rawCode == 77)
        #expect(SiloErrorCode.unknown(77).engineName == nil)
        #expect(SiloErrorCode(engineName: "no_such_code") == nil)
        #expect(SiloErrorCode.unknown(77).userMessage == "Silo failed with code 77.")
    }

    /// Words `guides/writing.md` and `plan/words.json` say not to write.
    static let bannedWords = [
        "sandbox", "dashboard", "monitoring", "observability", "safe", "secure", "proven",
        "operating system", "door", "wall", "hook", "judge", "label", "watch", "reversible",
        "inside fact", "outside fact", "block-for-deny",
    ]

    /// Whether `text` holds `word`, or its plural, as a word of its own, not inside a longer one.
    static func says(_ text: String, _ word: String) -> Bool {
        text.range(of: "\\b\(NSRegularExpression.escapedPattern(for: word))(?:s|es)?\\b", options: .regularExpression) != nil
    }

    @Test func theBannedWordCheckFindsWordsNotParts() {
        #expect(Self.says("a safe place", "safe"))
        #expect(Self.says("open the door.", "door"))
        #expect(Self.says("two doors", "door"))
        #expect(Self.says("block-for-deny here", "block-for-deny"))
        #expect(!Self.says("unsafely", "safe"))
        #expect(!Self.says("watchful hooks", "watch"))
        #expect(!Self.says("labeled", "label"))
    }

    @Test func everyMessageIsPlainAndUsesNoBannedWord() {
        var messages = SiloErrorCode.allCases.map(\.userMessage)
        messages.append(SiloError.decodingFailed("x").userMessage)
        messages.append(SiloError.unsupportedVersion(2).userMessage)
        for message in messages {
            #expect(!message.isEmpty)
            #expect(message.hasSuffix("."), "\(message)")
            #expect(!message.contains("_"), "an engine name leaked into \(message)")
            let lower = message.lowercased()
            for word in Self.bannedWords {
                #expect(!Self.says(lower, word), "\(message) says \(word)")
            }
        }
        // Each code says something of its own.
        #expect(Set(SiloErrorCode.allCases.map(\.userMessage)).count == 42)
    }

    @Test func anErrorDescribesItselfWithItsUserMessage() {
        let error = SiloError.failed(.portBusy, message: "port_busy")
        #expect(error.code == .portBusy)
        #expect(error.errorDescription == SiloErrorCode.portBusy.userMessage)
        #expect(SiloError.decodingFailed("x").code == nil)
        #expect(SiloError.failed(.expired, message: "a") != SiloError.failed(.expired, message: "b"))
    }
}
