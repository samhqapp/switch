import Foundation
import XCTest
@testable import AIManagerCore

final class PlatformAppLocationsTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "AppLocations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    private final class EmptyProfile: FileManager, @unchecked Sendable {
        let home: URL
        init(home: URL) { self.home = home; super.init() }
        override var homeDirectoryForCurrentUser: URL { home }
        override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [] }
    }

    func testDefaultPathsWithAnEmptyProfileFolderDoNotTrap() throws {
        let home = root.appending(path: "home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let paths = ManagerPaths.standard(fileManager: EmptyProfile(home: home))
        XCTAssertEqual(paths.orcaAccountsRoot.path,
                       home.appending(path: ManagerPaths.applicationSupportInHome).appending(path: "Orca/codex-accounts").path)
        XCTAssertEqual(paths.defaultHome.path, home.appending(path: ".codex").path)
    }
}
