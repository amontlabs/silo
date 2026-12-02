import Foundation
import Testing

@testable import SiloClient

@Suite struct ErrorCodeTests {
    @Test func everyCodeOfTheHeaderHasItsNumberAndName() {
        let header = headerErrorCodes()
        #expect(header.count == 43)
        #expect(SiloErrorCode.allCases.count == 43)
        for (name, raw) in header {
            let code = SiloErrorCode(rawCode: raw)
            #expect(code.rawCode == raw, "\(name)")
            #expect(code.engineName == name, "\(name)")
            #expect(SiloErrorCode(engineName: name) == code, "\(name)")
            if case .unknown = code { Issue.record("\(name) (\(raw)) has no case") }
        }
        // No two codes share a number or a name.
        #expect(Set(SiloErrorCode.allCases.map(\.rawCode)).count == 43)
        #expect(Set(SiloErrorCode.allCases.compactMap(\.engineName)).count == 43)
    }

    @Test func theEngineOwnsOneTo34AndTheClient1001To1011() {
        for code in SiloErrorCode.allCases {
            #expect(code.isEngineCode == (code.rawCode <= 34))
        }
        // 13 and 18 named failures of protocol v1 that v2 dropped: they name nothing, so no
        // number ever names two failures.
        #expect(SiloErrorCode.allCases.filter(\.isEngineCode).count == 32)
        #expect(Self.unnamed(SiloErrorCode(rawCode: 13)) == 13)
        #expect(Self.unnamed(SiloErrorCode(rawCode: 18)) == 18)
        #expect(SiloErrorCode(engineName: "already_set_up") == nil)
        #expect(SiloErrorCode(engineName: "cannot_drop_main") == nil)
    }

    /// The number of an `unknown` code, or nil for a named one.
    static func unnamed(_ code: SiloErrorCode) -> Int32? {
        if case .unknown(let unknown) = code { return unknown.rawCode }
        return nil
    }

    @Test func aNumberThisBuildDoesNotNameIsKept() {
        #expect(Self.unnamed(SiloErrorCode(rawCode: 0)) == 0)
        #expect(Self.unnamed(SiloErrorCode(rawCode: 35)) == 35)
        #expect(Self.unnamed(SiloErrorCode(rawCode: 1012)) == 1012)
        let unknown = SiloErrorCode(rawCode: 77)
        #expect(unknown.rawCode == 77)
        #expect(unknown.engineName == nil)
        #expect(SiloErrorCode(engineName: "no_such_code") == nil)
        #expect(unknown.userMessage == "Silo failed with code 77.")
    }

    /// Each number has one code: a number this build names is always its own case, and `unknown`
    /// holds only the numbers it does not name. `unknown` cannot be written outside
    /// `init(rawCode:)`, so `.unknown(1)` beside `.engineUnreachable` does not compile.
    @Test func everyNumberHasExactlyOneCode() {
        let named = Set(SiloErrorCode.table.map(\.raw))
        for raw in Array(Int32(-2)...1100) + [.min, .max] {
            let code = SiloErrorCode(rawCode: raw)
            #expect(code.rawCode == raw)
            #expect(SiloErrorCode(rawCode: code.rawCode) == code)
            #expect((Self.unnamed(code) == nil) == named.contains(raw), "\(raw)")
        }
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
        #expect(Set(SiloErrorCode.allCases.map(\.userMessage)).count == 43)
    }

    @Test func anErrorDescribesItselfWithItsUserMessage() {
        let error = SiloError.failed(.portBusy, message: "port_busy")
        #expect(error.code == .portBusy)
        #expect(error.errorDescription == SiloErrorCode.portBusy.userMessage)
        #expect(SiloError.decodingFailed("x").code == nil)
        #expect(SiloError.failed(.expired, message: "a") != SiloError.failed(.expired, message: "b"))
    }
}
