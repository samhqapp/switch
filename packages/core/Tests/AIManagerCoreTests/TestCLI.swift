import Foundation

/// The launcher can keep synthetic homes under its isolated test root.
var testTemporaryDirectory: URL {
    if let root = ProcessInfo.processInfo.environment["AI_MANAGER_ROOT"], !root.isEmpty {
        return URL(fileURLWithPath: root, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory
}

/// Fake command-line tools for tests.
enum TestCLI {
    static let trueExecutable = URL(fileURLWithPath: "/usr/bin/true")
    static let sleepExecutable = URL(fileURLWithPath: "/bin/sleep")
    static let searchPath = "/usr/bin:/bin"

    /// Writes `script` (a POSIX shell script with its `#!` line) as a runnable fake CLI at `url` and returns what to run.
    @discardableResult
    static func write(_ script: String, to url: URL, permissions: Int = 0o755) throws -> URL {
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url
    }

    /// Lets other users read the file.
    static func shareWithOthers(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }
}
