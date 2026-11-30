import Foundation

func normalizedPathSeparators(_ path: String) -> String {
    path
}

func equalPathNames(_ lhs: String, _ rhs: String) -> Bool {
    lhs == rhs
}

func backupPathKey(_ path: String) -> String {
    path
}

func isSafeRelativeComponent(_ part: Substring) -> Bool {
    guard !part.isEmpty, part != ".", part != ".." else { return false }
    return true
}

/// True for a path that does not depend on the working folder (plan unit P8).
func isAbsolutePath(_ path: String) -> Bool {
    return path.hasPrefix("/")
}

/// Where a command named `name` can live, for each folder in the environment's `PATH`, in search order.
func executableCandidates(named name: String, environment: [String: String]) -> [URL] {
    return (environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)).appending(path: name) }
}

extension FileManager.DirectoryEnumerator {
    /// Does not descend into the link just returned.
    func skipLinkDescendants() {
        skipDescendants()
    }
}

enum Links {
    /// Creates a symbolic link at `link` that points to the absolute `target`.
    static func create(at link: URL, to target: URL, fileManager: FileManager) throws {
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
    }

    /// Makes `link` a second name (hard link) for the existing file `file`.
    static func hardLink(at link: URL, to file: URL, fileManager: FileManager) throws {
        try fileManager.linkItem(at: file, to: link)
    }

    /// The link's target with "/" separators, so it compares equal to the `URL.path` or relative path it was made from.
    static func destination(of link: URL, fileManager: FileManager) throws -> String {
        let raw = try fileManager.destinationOfSymbolicLink(atPath: link.path)
        return raw
    }
}
