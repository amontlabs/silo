import AppKit
import SwiftUI

enum CodeLanguage: Sendable {
    case typescript, zig
    /// JSON, and a JSONL payload line by line.
    case json
    /// A command line: the program, its flags, its words and what it pipes to.
    case command
    case config
    case plain

    static func infer(fromPath path: String) -> CodeLanguage {
        let name = (path as NSString).lastPathComponent.lowercased()
        // `.env` has no extension to the system, and `.env.local` and `prod.env` end in a word
        // that is not a type.
        if name == ".env" || name.hasPrefix(".env.") {
            return .config
        }
        switch (name as NSString).pathExtension {
        case "ts", "tsx", "js", "jsx", "mjs", "cjs": return .typescript
        case "zig": return .zig
        case "json", "jsonl", "ndjson": return .json
        case "sh", "bash", "zsh": return .command
        case "yml", "yaml", "toml", "ini", "env": return .config
        default: return name.hasSuffix("rc") ? .config : .plain
        }
    }
}

/// A small line highlighter for diffs, JSONL payloads and commands. It colors one line at a
/// time and can lay a wash behind the part of the line that changed. It is pure: the same line
/// always gives the same result, and a line longer than `maximumHighlightedLength` is not
/// highlighted at all, so a huge line costs one pass and never stalls the window.
enum CodeSyntax {
    /// Lines longer than this, in UTF-8 bytes, come back as plain mono text.
    static let maximumHighlightedLength = 16 * 1024

    enum TokenKind: Sendable { case plain, keyword, type, function, string, comment, number, punctuation }

    struct Token: Equatable, Sendable {
        let text: String
        let kind: TokenKind
    }

    /// A run of one kind, and whether it lies in the changed part of the line.
    struct Segment: Equatable, Sendable {
        let text: String
        let kind: TokenKind
        let emphasized: Bool
    }

    /// For SwiftUI `Text`.
    /// - Parameters:
    ///   - emphasis: The changed part of the line, as character offsets into `code`.
    ///   - emphasisColor: The wash laid behind that part.
    static func render(
        _ code: String,
        language: CodeLanguage = .typescript,
        emphasis: Range<Int>? = nil,
        emphasisColor: Color? = nil,
        palette: Palette
    ) -> AttributedString {
        var out = AttributedString()
        for segment in segments(code, language: language, emphasis: emphasisColor == nil ? nil : emphasis) {
            // Set by attribute key, which needs no key path and so compiles cleanly under every
            // concurrency setting.
            var run = AttributedString(segment.text)
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] =
                palette.color(token(for: segment))
            if segment.emphasized {
                run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = emphasisColor
            }
            out.append(run)
        }
        return out
    }

    /// For AppKit text and table cells. The same colors, from the same swatches.
    static func renderAppKit(
        _ code: String,
        language: CodeLanguage = .typescript,
        emphasis: Range<Int>? = nil,
        emphasisColor: NSColor? = nil,
        font: NSFont = .siloMono(.body),
        palette: Palette
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for segment in segments(code, language: language, emphasis: emphasisColor == nil ? nil : emphasis) {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: palette.nsColor(token(for: segment))
            ]
            if segment.emphasized, let emphasisColor {
                attributes[.backgroundColor] = emphasisColor
            }
            out.append(NSAttributedString(string: segment.text, attributes: attributes))
        }
        return out
    }

    /// Comments and punctuation are too faint on the stronger wash, so there they take full ink.
    private static func token(for segment: Segment) -> Palette.Token {
        switch segment.kind {
        case .plain: .ink
        case .keyword: .synKw
        case .type: .synType
        case .function: .synFn
        case .string: .synStr
        case .number: .synNum
        case .comment: segment.emphasized ? .ink : .synCmt
        case .punctuation: segment.emphasized ? .ink : .ink2
        }
    }

    /// The line cut into runs of one kind, and again at the edges of the changed part.
    static func segments(_ code: String, language: CodeLanguage, emphasis: Range<Int>? = nil) -> [Segment] {
        let all = tokens(code, language: language)
        // With no changed part there is nothing to cut: a huge line, which is one token, is
        // returned as it is, without being walked.
        guard let emphasis, !emphasis.isEmpty else {
            return all.map { Segment(text: $0.text, kind: $0.kind, emphasized: false) }
        }
        var out: [Segment] = []
        var offset = 0
        for token in all {
            let characters = Array(token.text)
            let span = offset..<(offset + characters.count)
            offset = span.upperBound
            guard emphasis.overlaps(span) else {
                out.append(Segment(text: token.text, kind: token.kind, emphasized: false))
                continue
            }
            let lower = max(emphasis.lowerBound, span.lowerBound) - span.lowerBound
            let upper = min(emphasis.upperBound, span.upperBound) - span.lowerBound
            for (range, emphasized) in [(0..<lower, false), (lower..<upper, true), (upper..<characters.count, false)] where !range.isEmpty {
                out.append(Segment(text: String(characters[range]), kind: token.kind, emphasized: emphasized))
            }
        }
        return out
    }

    static func tokens(_ code: String, language: CodeLanguage) -> [Token] {
        guard !code.isEmpty else { return [] }
        guard language != .plain, code.utf8.count <= maximumHighlightedLength else {
            return [Token(text: code, kind: .plain)]
        }

        let chars = Array(code)
        var runs: [(range: Range<Int>, kind: TokenKind)] = []

        func emit(_ range: Range<Int>, _ kind: TokenKind) {
            guard !range.isEmpty else { return }
            if let last = runs.last, last.kind == kind, last.range.upperBound == range.lowerBound,
               kind == .plain || kind == .punctuation {
                runs[runs.count - 1] = (last.range.lowerBound..<range.upperBound, kind)
            } else {
                runs.append((range, kind))
            }
        }

        func finish() -> [Token] {
            runs.map { Token(text: String(chars[$0.range]), kind: $0.kind) }
        }

        // A line of a config file is a comment only when it starts with the comment mark.
        if language == .config,
           let first = chars.firstIndex(where: { !$0.isWhitespace }),
           chars[first] == "#" || chars[first] == ";" {
            emit(0..<first, .plain)
            emit(first..<chars.count, .comment)
            return finish()
        }

        let quotes = quoteCharacters(for: language)
        // In a command, the first word after the start, a pipe, `&&`, `||` or `;` is a program.
        var expectsProgram = true
        var index = 0
        while index < chars.count {
            let char = chars[index]

            if startsLineComment(chars, at: index, language: language) {
                emit(index..<chars.count, .comment)
                break
            }

            if quotes.contains(char) {
                var end = index + 1
                // Inside single quotes a command takes every character as it is, a backslash too.
                let literal = language == .command && char == "'"
                while end < chars.count, chars[end] != char {
                    end += chars[end] == "\\" && !literal ? 2 : 1
                }
                end = min(end + 1, chars.count)
                emit(index..<end, language == .json && isFollowedByColon(chars, from: end) ? .function : .string)
                index = end
                expectsProgram = false
                continue
            }

            if language == .command, char == "$" || char == "-" && isCommandFlagStart(chars, at: index) {
                var end = index + 1
                while end < chars.count, isCommandWordPart(chars[end]) { end += 1 }
                emit(index..<end, char == "$" ? .type : .keyword)
                index = end
                expectsProgram = false
                continue
            }

            if isWordStart(char, language: language) {
                var end = index + 1
                while end < chars.count, isWordPart(chars[end], language: language) { end += 1 }
                let word = String(chars[index..<end])
                let called = end < chars.count && chars[end] == "("
                if language == .command, expectsProgram {
                    emit(index..<end, .function)
                } else {
                    emit(index..<end, kind(of: word, called: called, language: language))
                }
                index = end
                expectsProgram = false
                continue
            }

            if char.isNumber {
                var end = index + 1
                while end < chars.count, chars[end].isNumber || chars[end].isLetter || chars[end] == "." || chars[end] == "_" {
                    end += 1
                }
                emit(index..<end, .number)
                index = end
                expectsProgram = false
                continue
            }

            if language == .command, char == "|" || char == ";" || char == "&" {
                expectsProgram = true
            }
            emit(index..<(index + 1), char.isWhitespace ? .plain : .punctuation)
            index += 1
        }
        return finish()
    }

    private static let typescriptKeywords: Set<String> = [
        "import", "export", "from", "as", "default", "function", "const", "let", "var", "return", "if", "else",
        "for", "of", "in", "while", "do", "switch", "case", "break", "continue", "throw", "try", "catch", "finally",
        "new", "async", "await", "class", "extends", "implements", "interface", "type", "enum", "readonly", "static",
        "public", "private", "protected", "typeof", "instanceof", "is", "this", "super", "true", "false", "null",
        "undefined"
    ]
    private static let typescriptTypes: Set<String> = [
        "string", "number", "boolean", "unknown", "void", "any", "never", "object", "bigint", "symbol"
    ]
    private static let zigKeywords: Set<String> = [
        "const", "var", "fn", "pub", "return", "if", "else", "try", "catch", "defer", "errdefer", "comptime", "struct",
        "enum", "union", "switch", "for", "while", "break", "continue", "test", "error", "orelse", "and", "or", "null",
        "undefined", "true", "false"
    ]
    private static let zigTypes: Set<String> = [
        "void", "bool", "u8", "u16", "u32", "u64", "i32", "i64", "usize", "isize", "f32", "f64", "anytype", "type"
    ]
    private static let commandKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac", "in", "export"
    ]
    private static let literalKeywords: Set<String> = ["true", "false", "null"]

    private static func kind(of word: String, called: Bool, language: CodeLanguage) -> TokenKind {
        switch language {
        case .typescript:
            if typescriptKeywords.contains(word) { return .keyword }
            if typescriptTypes.contains(word) { return .type }
            if called { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .zig:
            if word.hasPrefix("@") { return .function }
            if zigKeywords.contains(word) { return .keyword }
            if zigTypes.contains(word) { return .type }
            if called { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .command:
            return commandKeywords.contains(word) ? .keyword : .plain
        case .json, .config:
            return literalKeywords.contains(word) ? .keyword : .plain
        case .plain:
            return .plain
        }
    }

    private static func quoteCharacters(for language: CodeLanguage) -> Set<Character> {
        switch language {
        case .typescript: ["\"", "'", "`"]
        case .config, .command: ["\"", "'"]
        case .zig, .json: ["\""]
        case .plain: []
        }
    }

    private static func startsLineComment(_ chars: [Character], at index: Int, language: CodeLanguage) -> Bool {
        switch language {
        case .typescript, .zig:
            chars[index] == "/" && index + 1 < chars.count && chars[index + 1] == "/"
        case .config, .command:
            chars[index] == "#" && (index == 0 || chars[index - 1].isWhitespace)
        case .json, .plain:
            false
        }
    }

    private static func isFollowedByColon(_ chars: [Character], from index: Int) -> Bool {
        var cursor = index
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        return cursor < chars.count && chars[cursor] == ":"
    }

    private static func isWordStart(_ char: Character, language: CodeLanguage) -> Bool {
        char.isLetter || char == "_" || (language != .command && char == "$") || (char == "@" && language == .zig)
    }

    private static func isWordPart(_ char: Character, language: CodeLanguage) -> Bool {
        if language == .command {
            return isCommandWordPart(char) || char == "." || char == "/"
        }
        return char.isLetter || char.isNumber || char == "_" || char == "$"
    }

    private static func isCommandWordPart(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_" || char == "-"
    }

    /// A `-` starts a flag when it opens a word and a letter or another dash follows.
    private static func isCommandFlagStart(_ chars: [Character], at index: Int) -> Bool {
        let opensWord = index == 0 || chars[index - 1].isWhitespace
        guard opensWord, index + 1 < chars.count else { return false }
        return chars[index + 1].isLetter || chars[index + 1] == "-"
    }
}
