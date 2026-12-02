import Foundation

/// What the app says of a link a program inside a computer asked to open in the owner's
/// browser, beside the link itself.
public enum LinkHost {
    /// The host the link leads to, only when the link names it plainly: http or https, with no
    /// user part and no character a browser might read another way, and a host written as it
    /// reads, in ASCII letters, digits, dots and dashes, with no label in punycode. Otherwise
    /// only the link itself is shown, exactly as the engine holds it.
    ///
    /// A browser reads a host whose last label starts with a digit as an IPv4 address, written
    /// in decimal, octal or hex and in one to four parts: `2130706433`, `0x7f.1` and `127.1` are
    /// all 127.0.0.1. Of those only the form that reads one way is plain: four decimal parts of
    /// 0 to 255, none with a leading zero. A name's last label starts with a letter, as every
    /// top-level domain does (the rule of the engine's `validHost`).
    public static func plain(of url: String) -> String? {
        guard !url.contains("\\"), !url.contains("@"), let parts = URLComponents(string: url),
              parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.percentEncodedHost, !host.isEmpty,
              host.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "." || $0 == "-") }),
              !host.split(separator: ".").contains(where: { $0.lowercased().hasPrefix("xn--") })
        else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // One dot at the end is the root, which a browser drops before it reads the last label.
        let named = labels.last == "" ? labels.dropLast() : labels[...]
        guard let first = named.last?.unicodeScalars.first else { return nil }
        if ("0"..."9").contains(first) && !isDottedQuad(labels) { return nil }
        return host
    }

    /// Four decimal parts of 0 to 255, none with a leading zero.
    private static func isDottedQuad(_ labels: [Substring]) -> Bool {
        labels.count == 4 && labels.allSatisfy { label in
            guard (1...3).contains(label.utf8.count), label.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  label.utf8.count == 1 || label.utf8.first != 0x30, let n = Int(label)
            else { return false }
            return n <= 255
        }
    }
}
