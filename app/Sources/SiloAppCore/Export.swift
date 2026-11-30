import Darwin
import Foundation
import SiloClient

/// Why an export did not happen.
public enum ExportFailure: Error, Equatable, Sendable {
    case engine(SiloError)
    /// The app is not following the engine now.
    case notConnected
    /// The engine has another history than the one the receipt was shown in.
    case otherHistory
    case pathNotAbsolute
    case pathGoesUp
    case folderMissing
    case fileIsLink

    public var userMessage: String {
        switch self {
        case .engine(let e): e.userMessage
        case .notConnected: UserText.notConnectedForAction
        case .otherHistory: UserText.otherHistory
        case .pathNotAbsolute: UserText.exportPathNotAbsolute
        case .pathGoesUp: UserText.exportPathGoesUp
        case .folderMissing: UserText.exportFolderMissing
        case .fileIsLink: UserText.exportFileIsLink
        }
    }
}

enum ExportPath {
    /// The path the engine writes to: its folder with every symbolic link resolved, since the
    /// engine writes through none (`/tmp` is one on macOS), and the file name as given. A path
    /// that is relative, goes up with `..`, names a folder that does not exist, or names a file
    /// that is itself a link is refused. Touches the disk: call it off the main actor.
    static func resolve(_ path: String) -> Result<String, ExportFailure> {
        guard path.hasPrefix("/") else { return .failure(.pathNotAbsolute) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.contains(where: { $0 == ".." || $0 == "." }) else { return .failure(.pathGoesUp) }
        guard let name = parts.last, !name.isEmpty else { return .failure(.pathNotAbsolute) }
        let folder = "/" + parts.dropLast().joined(separator: "/")
        // `realpath`, not `URL.resolvingSymlinksInPath`, which takes `/private` back off
        // `/private/tmp` and so leaves the link `/tmp` in place.
        guard let resolved = realpath(folder, nil) else { return .failure(.folderMissing) }
        let real = String(cString: resolved)
        free(resolved)
        var info = stat()
        guard stat(real, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return .failure(.folderMissing) }
        let target = (real == "/" ? "" : real) + "/" + name
        var leaf = stat()
        if lstat(target, &leaf) == 0, (leaf.st_mode & S_IFMT) == S_IFLNK { return .failure(.fileIsLink) }
        return .success(target)
    }
}
