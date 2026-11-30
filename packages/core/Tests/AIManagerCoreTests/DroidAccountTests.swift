import Foundation
import XCTest
@testable import AIManagerCore
import CryptoKit
import Darwin

final class DroidAccountTests: XCTestCase {
    private var root: URL!
    private var paths: ManagerPaths!
    private let fm = FileManager.default
    private enum Interrupted: Error { case fault }

    private final class BindingConditions: @unchecked Sendable {
        private let lock = NSLock()
        private var runningValue = false
        private var failureValue = false
        private var attemptsValue = 0
        private var rotationValue = false
        var running: Bool {
            get { lock.withLock { runningValue } }
            set { lock.withLock { runningValue = newValue } }
        }
        var failInitialization: Bool {
            get { lock.withLock { failureValue } }
            set { lock.withLock { failureValue = newValue } }
        }
        var attempts: Int { lock.withLock { attemptsValue } }
        var rotateNextInitialization: Bool {
            get { lock.withLock { rotationValue } }
            set { lock.withLock { rotationValue = newValue } }
        }
        func initialize() throws -> Bool {
            try lock.withLock {
                attemptsValue += 1
                if failureValue { throw AIManagerError.operationFailed("Synthetic initialization failure") }
                let rotation = rotationValue
                rotationValue = false
                return rotation
            }
        }
    }

    override func setUpWithError() throws {
        let scratch = ProcessInfo.processInfo.environment["AGENT_DATA_DIR"]
            ?? ProcessInfo.processInfo.environment["TMPDIR"] ?? fm.temporaryDirectory.path
        root = URL(fileURLWithPath: scratch).appending(path: "switch/DroidAccountTests-\(UUID().uuidString)")
        try CoreSupport.privateDirectory(root, fileManager: fm)
        // Opaque synthetic bytes only. This executable cannot call Droid or the Keychain.
        let script = """
        #!/bin/sh
        set -eu
        umask 077
        test -n "$FACTORY_HOME_OVERRIDE"
        test -z "${FACTORY_API_KEY:-}"
        if test "${1:-}" = doctor; then
          test "$2" = --auth
          test "$3" = --json
          fake_root=$(dirname "$0")
          printf '%s\\n%s\\n%s\\n' "$FACTORY_HOME_OVERRIDE" "$FACTORY_DISABLE_KEYRING" "$0" > "$fake_root/doctor-invocation"
          # A simulated token refresh rewrites the login in place, as the real doctor can.
          test ! -f "$fake_root/doctor-rewrite" || cp "$fake_root/doctor-rewrite" "$FACTORY_HOME_OVERRIDE/.factory/auth.v2.loginkeychain"
          test -f "$fake_root/doctor.json" || exit 1
          cat "$fake_root/doctor.json"
          exit 0
        fi
        mkdir -p "$FACTORY_HOME_OVERRIDE/.factory"
        printf 'synthetic-login-B' > "$FACTORY_HOME_OVERRIDE/.factory/auth.v2.loginkeychain"
        """
        let fake = try TestCLI.write(script, to: root.appending(path: "fake-droid"), permissions: 0o700)
        try TestCLI.write(script, to: root.appending(path: "bundled-droid"), permissions: 0o700)
        paths = .init(applicationSupport: root.appending(path: "support"),
            credentialStore: root.appending(path: "user/.switch/codex"),
            defaultHome: root.appending(path: "user/.codex"), sharedRoot: root.appending(path: "user/.codex"),
            orcaAccountsRoot: root.appending(path: "orca"), droidExecutable: fake, isolationRoot: root)
        try writeLogin(paths.droidHome, value: "synthetic-login-A")
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func manager(fault: FaultPoint? = nil, processes: [DroidProcess] = []) throws -> AccountManager {
        try AccountManager(paths: paths, writerCheck: { _ in .inactive },
            faultInjector: { if $0 == fault { throw Interrupted.fault } }, droidProcessLister: { processes })
    }

    private func writeLogin(_ home: URL, value: String, fallback: Bool = false) throws {
        try CoreSupport.privateDirectory(home, fileManager: fm)
        for name in DroidProviderAdapter.authNames where CoreSupport.entryExists(home.appending(path: name)) {
            try fm.removeItem(at: home.appending(path: name))
        }
        try CoreSupport.atomicWrite(Data(value.utf8), to: home.appending(path: fallback ? "auth.v2.file" : "auth.v2.loginkeychain"), fileManager: fm)
        if fallback { try CoreSupport.atomicWrite(Data("synthetic-key".utf8), to: home.appending(path: "auth.v2.key"), fileManager: fm) }
    }

    private func accounts(_ manager: AccountManager) async throws -> (AccountRecord, AccountRecord) {
        let first = try await manager.importDroidAccount(name: "Personal")
        let start = try await manager.startAccountLogin(providerID: .droid)
        let exit = try await manager.run(start.launchSpec)
        XCTAssertEqual(exit, 0)
        let check = try await manager.checkAccountLogin(id: start.session.id, droidName: "Work")
        return (first, try XCTUnwrap(check.account))
    }

    private func bindingManager(_ conditions: BindingConditions, fault: FaultPoint? = nil,
                                reader: DroidLoginReader = .init()) throws -> AccountManager {
        let testPaths = try XCTUnwrap(paths)
        return try AccountManager(paths: testPaths, writerCheck: { _ in .inactive },
            faultInjector: { if $0 == fault { throw Interrupted.fault } },
            droidProcessLister: {
                conditions.running ? [.init(pid: 999_999, bundleID: "com.factory.app", home: testPaths.droidHome)] : []
            }, droidLoginReader: reader, droidSessionInitializer: { id, cwd, title in
                let rotate = try conditions.initialize()
                let live = try Data(contentsOf: testPaths.droidHome.appending(path: "auth.v2.loginkeychain"))
                let organization: String
                switch live {
                case Data("synthetic-login-A".utf8): organization = "synthetic-source"
                case Data("synthetic-login-B".utf8): organization = "synthetic-target"
                case Data("synthetic-login-B-refreshed".utf8): organization = "synthetic-target"
                default: throw AIManagerError.operationFailed("The synthetic live account is unknown.")
                }
                let native = testPaths.droidHome.appending(path: "sessions/-native/\(id.uuidString).jsonl")
                let header: [String: Any] = ["type": "session_start", "id": id.uuidString,
                    "cwd": cwd.path, "title": title, "organizationId": organization]
                try CoreSupport.atomicWrite(JSONSerialization.data(withJSONObject: header) + Data([10]),
                    to: native, fileManager: .default)
                if rotate {
                    try CoreSupport.atomicWrite(Data("synthetic-login-B-refreshed".utf8),
                        to: testPaths.droidHome.appending(path: "auth.v2.loginkeychain"), fileManager: .default)
                }
            })
    }

    private func boundToTarget(_ bytes: Data) -> Data {
        Data(String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"synthetic-source\"", with: "\"synthetic-target\"").utf8)
    }

    private func doctor(_ hint: String, status: String = "pass") throws {
        let data = try JSONSerialization.data(withJSONObject: ["results": [
            ["id": "auth.verify", "status": status, "detail": "authenticated as \(hint) via stored login session"]
        ]])
        try CoreSupport.atomicWrite(data, to: root.appending(path: "doctor.json"), fileManager: fm)
    }

    func testDoctorParsesOnlyPassingMaskedStoredLogin() throws {
        try doctor("S***@gmail.com")
        let data = try Data(contentsOf: root.appending(path: "doctor.json"))
        XCTAssertEqual(DroidProviderAdapter.identityHint(data), "s***@gmail.com")
        for hint in ["full@gmail.com", "bad***@", "s***@gmail.com extra", "s***@gmail.com\n", "s***@gmail.com\r", "s***@gmail.com\r\n", "s***@gmail.com\u{2028}"] {
            try doctor(hint)
            XCTAssertNil(DroidProviderAdapter.identityHint(try Data(contentsOf: root.appending(path: "doctor.json"))))
        }
        try doctor("s***@gmail.com", status: "fail")
        XCTAssertNil(DroidProviderAdapter.identityHint(try Data(contentsOf: root.appending(path: "doctor.json"))))
        XCTAssertNil(DroidProviderAdapter.identityHint(Data("unknown".utf8)))
    }

    func testDoctorImportStoresHintOnTheSourceHomeAndMatchingKeyringMode() async throws {
        try doctor("s***@gmail.com")
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        XCTAssertEqual(account.identity.email, "s***@gmail.com")
        var invocation = try String(contentsOf: root.appending(path: "doctor-invocation"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(String(invocation[0]), paths.droidHome.deletingLastPathComponent().path)
        XCTAssertEqual(invocation[1], "0")
        try writeLogin(paths.droidHome, value: "fallback", fallback: true)
        try doctor("d***@gmail.com")
        _ = try await manager.importDroidAccount(name: "Work")
        invocation = try String(contentsOf: root.appending(path: "doctor-invocation"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(invocation[1], "1")
    }

    func testDoctorNeverRunsOnACopyAndSavedCopyHoldsRefreshedBytes() async throws {
        try doctor("s***@gmail.com")
        try CoreSupport.atomicWrite(Data("refreshed-login".utf8), to: root.appending(path: "doctor-rewrite"), fileManager: fm)
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        let invocation = try String(contentsOf: root.appending(path: "doctor-invocation"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(String(invocation[0]), paths.droidHome.deletingLastPathComponent().path)
        XCTAssertEqual(try Data(contentsOf: account.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("refreshed-login".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("refreshed-login".utf8))
        let staging = paths.applicationSupport.appending(path: "staging")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])
        XCTAssertFalse(CoreSupport.entryExists(paths.droidHome.appending(path: "doctor-output.json")))
        // Re-sign-in: doctor runs on the staging home and its refreshed bytes are saved.
        let start = try await manager.startAccountLogin(accountID: account.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        try CoreSupport.atomicWrite(Data("refreshed-staging".utf8), to: root.appending(path: "doctor-rewrite"), fileManager: fm)
        let check = try await manager.checkAccountLogin(id: start.session.id)
        let staged = String(try String(contentsOf: root.appending(path: "doctor-invocation"), encoding: .utf8).split(separator: "\n")[0])
        XCTAssertNotEqual(staged, paths.droidHome.deletingLastPathComponent().path)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(check.account).credentialFile.appending(path: "auth.v2.loginkeychain")), Data("refreshed-staging".utf8))
    }

    func testLiveHomeImportPrefersBundledDroidButStagingKeepsResolved() async throws {
        try doctor("s***@gmail.com")
        let bundled = root.appending(path: "bundled-droid")
        paths.droidBundledExecutable = bundled
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        func executable() throws -> String { String(try String(contentsOf: root.appending(path: "doctor-invocation"), encoding: .utf8).split(separator: "\n")[2]) }
        XCTAssertEqual(try executable(), bundled.resolvingSymlinksInPath().path)
        let start = try await manager.startAccountLogin(accountID: account.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        _ = try await manager.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(try executable(), root.appending(path: "fake-droid").resolvingSymlinksInPath().path)
    }

    func testDoctorMismatchRejectsAndDiscardsStagingWithoutChangingAccountOrLive() async throws {
        try doctor("s***@gmail.com")
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        let before = try await manager.status()
        let start = try await manager.startAccountLogin(accountID: account.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        try doctor("d***@gmail.com")
        do { _ = try await manager.checkAccountLogin(id: start.session.id); XCTFail("Wrong mask accepted") }
        catch {
            XCTAssertEqual(error as? AIManagerError, .signInIdentityMismatch(signedIn: "d***@gmail.com", target: "s***@gmail.com"))
        }
        XCTAssertFalse(CoreSupport.entryExists(start.launchSpec.workingDirectory!))
        let after = try await manager.status()
        XCTAssertEqual(after.accounts, before.accounts)
        XCTAssertEqual(after.defaultAccountID(for: .droid), account.id)
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        let next = try await manager.startAccountLogin(providerID: .droid)
        try await manager.cancelAccountLogin(id: next.session.id)
    }

    func testDoctorMatchingMaskAcceptsAccountScopedRefresh() async throws {
        try doctor("s***@gmail.com")
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        let start = try await manager.startAccountLogin(accountID: account.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        let check = try await manager.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(check.account?.id, account.id)
        XCTAssertEqual(check.account?.identity.email, "s***@gmail.com")
        XCTAssertEqual(check.account?.identity.accountID, "Personal")
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
    }

    func testDoctorFailureAndUnknownFormatFallBackAndPreserveSavedHint() async throws {
        let manager = try manager()
        let fallback = try await manager.importDroidAccount(name: "No hint")
        XCTAssertNil(fallback.identity.email)
        XCTAssertTrue(fallback.verification.detail.contains("could not confirm"))
        try doctor("s***@gmail.com")
        let start = try await manager.startAccountLogin(accountID: fallback.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        _ = try await manager.checkAccountLogin(id: start.session.id)
        let retry = try await manager.startAccountLogin(accountID: fallback.id, confirmDroidAccount: true)
        _ = try await manager.run(retry.launchSpec)
        try CoreSupport.atomicWrite(Data("{\"results\": []}".utf8), to: root.appending(path: "doctor.json"), fileManager: fm)
        let check = try await manager.checkAccountLogin(id: retry.session.id)
        XCTAssertEqual(check.account?.identity.email, "s***@gmail.com")
        XCTAssertTrue(check.message.contains("could not confirm"))
    }

    func testDuplicateMaskRequiresConfirmationBeforeImportOrNewSignIn() async throws {
        try doctor("s***@gmail.com")
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Personal")
        let start = try await manager.startAccountLogin(providerID: .droid)
        _ = try await manager.run(start.launchSpec)
        do { _ = try await manager.checkAccountLogin(id: start.session.id, droidName: "Other"); XCTFail("Duplicate accepted") }
        catch {
            XCTAssertEqual(error as? DroidAccountError, .duplicateIdentity(name: "Personal", hint: "s***@gmail.com"))
            XCTAssertEqual(error.localizedDescription, "This looks like Personal (s***@gmail.com). Add it anyway?")
        }
        let status = try await manager.status()
        XCTAssertEqual(status.accounts.count, 1)
        let check = try await manager.checkAccountLogin(id: start.session.id, droidName: "Other", allowDuplicateDroid: true)
        XCTAssertNotEqual(check.account?.id, account.id)
        do { _ = try await manager.importDroidAccount(name: "Again"); XCTFail("Duplicate import accepted") }
        catch { XCTAssertEqual(error as? DroidAccountError, .duplicateIdentity(name: "Personal", hint: "s***@gmail.com")) }
    }

    private struct SyntheticKey: DroidLoginReader.KeyProvider {
        func key(interactive: Bool) throws -> Data { Data(repeating: 7, count: 32) }
    }

    /// A Keychain-format login sealed with the synthetic key, whose token names `subject`.
    private func sealedLogin(subject: String, nonce: UInt8 = 3) throws -> String {
        let payload = Data("{\"exp\":1,\"sub\":\"\(subject)\"}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let clear = try JSONSerialization.data(withJSONObject: ["access_token": "eyJhbGciOiJub25lIn0.\(payload).synthetic"])
        let box = try AES.GCM.seal(clear, using: SymmetricKey(data: Data(repeating: 7, count: 32)),
                                   nonce: AES.GCM.Nonce(data: Data(repeating: nonce, count: 16)))
        return [Data(box.nonce), box.tag, box.ciphertext].map { $0.base64EncodedString() }.joined(separator: ":")
    }

    func testEqualMasksWithDifferentTokenSubjectsAreDifferentAccounts() async throws {
        try doctor("s***@gmail.com")
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] },
            droidLoginReader: DroidLoginReader(keyProvider: SyntheticKey()))
        try writeLogin(paths.droidHome, value: sealedLogin(subject: "user_sam"))
        let first = try await manager.importDroidAccount(name: "Sam")
        // An expired token still names its account; a different subject is a different person.
        try writeLogin(paths.droidHome, value: sealedLogin(subject: "user_sara"))
        let added = await manager.importLiveLogins()
        XCTAssertEqual(added.count, 1)
        XCTAssertNotEqual(added.first?.id, first.id)
        try writeLogin(paths.droidHome, value: sealedLogin(subject: "user_sid"))
        let third = try await manager.importDroidAccount(name: "Sid")
        let saved = try await manager.status().accounts.filter { $0.identity.providerID == .droid }
        XCTAssertEqual(saved.count, 3)
        // The same subject with a fresh token is still a possible duplicate.
        try writeLogin(paths.droidHome, value: sealedLogin(subject: "user_sid", nonce: 5))
        do { _ = try await manager.importDroidAccount(name: "Again"); XCTFail("Same subject added without confirmation") }
        catch { XCTAssertEqual(error as? DroidAccountError, .duplicateIdentity(name: third.identity.accountID ?? "", hint: "s***@gmail.com")) }
        let again = await manager.importLiveLogins()
        XCTAssertTrue(again.isEmpty)
    }

    func testRenameChangesOnlyTheDroidName() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        let before = try await manager.status()
        let status = try await manager.renameAccount(first.id, to: "  Home laptop  ")
        let renamed = try XCTUnwrap(status.accounts.first { $0.id == first.id })
        XCTAssertEqual(renamed.identity.label, "Home laptop")
        XCTAssertEqual(renamed.identity.accountID, "Personal", "the add-time name stays as the automatic name")
        XCTAssertEqual(renamed.credentialDigest, first.credentialDigest)
        XCTAssertEqual(renamed.credentialFile, first.credentialFile)
        XCTAssertEqual(status.defaultAccountID(for: .droid), before.defaultAccountID(for: .droid))
        XCTAssertNil(status.accounts.first { $0.id == second.id }?.identity.label)
        XCTAssertEqual(status.accounts.map(\.id), before.accounts.map(\.id))
        // 100 characters, but each one is a 25-byte family emoji: too big for the names file.
        let heavy = String(repeating: "👨‍👩‍👧‍👦", count: 100)
        for bad in ["two\nlines", String(repeating: "x", count: 101), heavy, "line\u{2028}break", "para\u{2029}break"] {
            do { _ = try await manager.renameAccount(first.id, to: bad); XCTFail("Accepted the name \(bad.debugDescription)") }
            catch { guard case AIManagerError.invalidSource = error else { return XCTFail("Wrong error \(error)") } }
        }
        let coder = try await manager.renameAccount(second.id, to: "Coder 👩‍💻")
        XCTAssertEqual(coder.accounts.first { $0.id == second.id }?.identity.label, "Coder 👩‍💻", "emoji joiners are allowed")
        do { _ = try await manager.startAccountLogin(accountID: second.id); XCTFail("Signed in without asking") }
        catch DroidAccountError.confirmSignIn(let name) { XCTAssertEqual(name, "Coder 👩‍💻", "the question names the owner's name") }

        let reloaded = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        let saved = try await reloaded.status().accounts.first { $0.id == first.id }
        XCTAssertEqual(saved?.identity.label, "Home laptop")
        let reset = try await reloaded.renameAccount(first.id, to: "")
        XCTAssertNil(reset.accounts.first { $0.id == first.id }?.identity.label)
    }

    /// An older Switch rewrites accounts.json without names, so the names live in their own file. Names that the
    /// first rename build kept inside accounts.json move out on the next write.
    func testNamesSurviveAnOldRegistryWriterAndMoveOutOfTheRegistry() async throws {
        let manager = try manager()
        let (first, _) = try await accounts(manager)
        _ = try await manager.renameAccount(first.id, to: "Home laptop")
        let registryURL = paths.applicationSupport.appending(path: "accounts.json")
        let labelsURL = paths.applicationSupport.appending(path: "account-labels.json")
        XCTAssertFalse(try String(contentsOf: registryURL, encoding: .utf8).contains("Home laptop"))

        // The first rename build: names inside accounts.json and no names file.
        try fm.removeItem(at: labelsURL)
        var registry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: registryURL)) as? [String: Any])
        registry["labels"] = [first.id.uuidString.lowercased(): "Legacy name"]
        try JSONSerialization.data(withJSONObject: registry).write(to: registryURL)
        let legacy = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        let before = try await legacy.status()
        XCTAssertEqual(before.accounts.first { $0.id == first.id }?.identity.label, "Legacy name")
        _ = try await legacy.reorderAccounts(before.accounts.map(\.id).reversed())
        XCTAssertFalse(try String(contentsOf: registryURL, encoding: .utf8).contains("Legacy name"))
        let after = try await legacy.status()
        XCTAssertEqual(after.accounts.first { $0.id == first.id }?.identity.label, "Legacy name")

        // Malformed or oversized legacy names are dropped and never block status or a registry write.
        for bad in [[first.id.uuidString.lowercased(): 7] as [String: Any],
                    [first.id.uuidString.lowercased(): String(repeating: "x", count: 1_024 * 1_024 + 1)]] {
            try? fm.removeItem(at: labelsURL)
            registry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: registryURL)) as? [String: Any])
            registry["labels"] = bad
            try JSONSerialization.data(withJSONObject: registry).write(to: registryURL)
            let reader = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
            let status = try await reader.status()
            _ = try await reader.reorderAccounts(status.accounts.map(\.id).reversed())
            let reread = try await reader.status()
            XCTAssertNil(reread.accounts.first { $0.id == first.id }?.identity.label)
        }
    }

    /// A broken names file never breaks the account list, and no rename overwrites names it could not read.
    func testABrokenNamesFileIsSkippedAndNeverOverwritten() async throws {
        let manager = try manager()
        let (first, _) = try await accounts(manager)
        let labelsURL = paths.applicationSupport.appending(path: "account-labels.json")
        for broken in [Data("not json".utf8), Data(repeating: 0x20, count: 1_024 * 1_024 + 1)] {
            try broken.write(to: labelsURL)
            let status = try await manager.status()
            XCTAssertNil(status.accounts.first { $0.id == first.id }?.identity.label)
            do { _ = try await manager.renameAccount(first.id, to: "Lost"); XCTFail("Renamed over an unreadable names file") }
            catch { guard case AIManagerError.invalidSource = error else { return XCTFail("Wrong error \(error)") } }
            XCTAssertEqual(try Data(contentsOf: labelsURL), broken)
        }
        // A name whose account this build cannot list (a provider missing from the catalog) is kept.
        let other = UUID().uuidString.lowercased()
        try JSONSerialization.data(withJSONObject: [other: "Kept"]).write(to: labelsURL)
        _ = try await manager.renameAccount(first.id, to: "Fixed")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: labelsURL)) as? [String: String])
        XCTAssertEqual(saved, [other: "Kept", first.id.uuidString.lowercased(): "Fixed"])
    }

    /// Signing in again keeps working for a Droid name that today's name rules refuse.
    func testSignInAgainKeepsAnOldLongDroidName() async throws {
        let manager = try manager()
        let (first, _) = try await accounts(manager)
        let registryURL = paths.applicationSupport.appending(path: "accounts.json")
        let long = String(repeating: "👨‍👩‍👧‍👦", count: 30)
        let text = try String(contentsOf: registryURL, encoding: .utf8).replacingOccurrences(of: "\"Personal\"", with: "\"\(long)\"")
        try Data(text.utf8).write(to: registryURL)
        XCTAssertThrowsError(try AccountManager.accountName(long), "the test name must break today's rules")
        let reloaded = try AccountManager(paths: paths, writerCheck: { _ in .inactive }, droidProcessLister: { [] })
        do { _ = try await reloaded.startAccountLogin(accountID: first.id); XCTFail("Signed in without asking") }
        catch DroidAccountError.confirmSignIn(let name) { XCTAssertEqual(name, long) }
        let start = try await reloaded.startAccountLogin(accountID: first.id, confirmDroidAccount: true)
        _ = try await reloaded.run(start.launchSpec)
        let check = try await reloaded.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(check.state, .completed, check.message)
        XCTAssertEqual(check.account?.identity.accountID, long)
    }

    func testImportOpaqueLoginAndPrivateCopiesWithoutChangingLiveFiles() async throws {
        let manager = try manager()
        let history = paths.droidHome.appending(path: "sessions-index.json")
        try Data("keep history".utf8).write(to: history)
        let account = try await manager.importDroidAccount(name: "Personal")
        XCTAssertEqual(account.identity.accountID, "Personal")
        XCTAssertNil(account.identity.email)
        XCTAssertEqual(account.credentialFile, paths.droidCredentialStore.appending(path: account.id.uuidString))
        XCTAssertEqual(try Data(contentsOf: account.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        XCTAssertEqual(try Data(contentsOf: history), Data("keep history".utf8))
        XCTAssertEqual((try fm.attributesOfItem(atPath: account.credentialFile.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((try fm.attributesOfItem(atPath: account.credentialFile.appending(path: "auth.v2.loginkeychain").path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let status = try await manager.status()
        XCTAssertEqual(status.defaultAccountID(for: .droid), account.id)
        XCTAssertNil(status.defaultAccountID)
    }

    func testSwitchCapturesRotatedOutgoingFilesAndPreservesHistory() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        try writeLogin(paths.droidHome, value: "rotated-A", fallback: true)
        let history = paths.droidHome.appending(path: "state/history.json")
        try CoreSupport.privateDirectory(history.deletingLastPathComponent(), fileManager: fm)
        try Data("unchanged".utf8).write(to: history)
        _ = try await manager.switchDefault(to: second.id)
        XCTAssertEqual(try Data(contentsOf: first.credentialFile.appending(path: "auth.v2.file")), Data("rotated-A".utf8))
        XCTAssertFalse(CoreSupport.entryExists(paths.droidHome.appending(path: "auth.v2.key")))
        XCTAssertFalse(CoreSupport.entryExists(paths.droidHome.appending(path: "auth.v2.file")))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
        _ = try await manager.switchDefault(to: first.id)
        XCTAssertFalse(CoreSupport.entryExists(paths.droidHome.appending(path: "auth.v2.loginkeychain")))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.file")), Data("rotated-A".utf8))
        XCTAssertEqual(try Data(contentsOf: history), Data("unchanged".utf8))
    }

    func testSwitchKeepsOriginalSessionResumableByRebindingOrganization() async throws {
        let testPaths = try XCTUnwrap(paths)
        let manager = try AccountManager(paths: testPaths, writerCheck: { _ in .inactive },
            droidProcessLister: { [] }, droidSessionInitializer: { id, cwd, title in
                let live = testPaths.droidHome.appending(path: "auth.v2.loginkeychain")
                guard try Data(contentsOf: live) == Data("synthetic-login-B".utf8) else {
                    throw AIManagerError.operationFailed("The destination account is not active.")
                }
                let native = testPaths.droidHome.appending(path: "sessions/-native/\(id.uuidString).jsonl")
                try CoreSupport.privateDirectory(native.deletingLastPathComponent(), fileManager: .default)
                let header: [String: Any] = ["type": "session_start", "id": id.uuidString,
                    "cwd": cwd.path, "title": title, "organizationId": "synthetic-target"]
                try CoreSupport.atomicWrite(JSONSerialization.data(withJSONObject: header) + Data([0x0A]),
                    to: native, fileManager: .default)
            })
        let (_, second) = try await accounts(manager)
        let original = try writeConversation()
        let originalBytes = try Data(contentsOf: original)
        let settings = original.deletingPathExtension().appendingPathExtension("settings.json")
        let settingsBytes = Data("{\"model\":\"synthetic-model\",\"autonomyLevel\":\"off\"}".utf8)
        try CoreSupport.atomicWrite(settingsBytes, to: settings, fileManager: fm)

        let result = try await manager.switchDefault(to: second.id)

        XCTAssertEqual(result.accountID, second.id)
        let resumedBytes = try Data(contentsOf: original)
        let firstLine = try XCTUnwrap(resumedBytes.firstIndex(of: 0x0A))
        let resumedHeader = try XCTUnwrap(JSONSerialization.jsonObject(with: resumedBytes.prefix(upTo: firstLine)) as? [String: Any])
        // Native resume looks up this original UUID and rejects a different organization.
        XCTAssertEqual(resumedHeader["organizationId"] as? String, "synthetic-target",
            "The original session ID still fails resume after switching accounts.")
        XCTAssertEqual(resumedHeader["id"] as? String, original.deletingPathExtension().lastPathComponent)
        let expected = Data(String(decoding: originalBytes, as: UTF8.self)
            .replacingOccurrences(of: "\"synthetic-source\"", with: "\"synthetic-target\"").utf8)
        XCTAssertEqual(resumedBytes, expected, "Only the original header's organization ID may change.")
        XCTAssertEqual(try Data(contentsOf: settings), settingsBytes)
    }

    func testSwitchBindsOriginalConversationAfterPublishingTheNewLogin() async throws {
        let testPaths = try XCTUnwrap(paths)
        let manager = try AccountManager(paths: testPaths, writerCheck: { _ in .inactive },
            droidProcessLister: { [] }, droidSessionInitializer: { id, cwd, title in
                let live = testPaths.droidHome.appending(path: "auth.v2.loginkeychain")
                guard try Data(contentsOf: live) == Data("synthetic-login-B".utf8) else {
                    throw AIManagerError.operationFailed("The destination account is not active.")
                }
                let destination = testPaths.droidHome.appending(path: "sessions/-native/\(id.uuidString).jsonl")
                try CoreSupport.privateDirectory(destination.deletingLastPathComponent(), fileManager: .default)
                let header: [String: Any] = ["type": "session_start", "id": id.uuidString,
                    "cwd": cwd.path, "title": title, "organizationId": "synthetic-target"]
                var data = try JSONSerialization.data(withJSONObject: header)
                data.append(0x0A)
                try CoreSupport.atomicWrite(data, to: destination, fileManager: .default)
            })
        let (_, second) = try await accounts(manager)
        let original = try writeConversation()
        let originalBytes = try Data(contentsOf: original)
        let result = try await manager.switchDefault(to: second.id)
        XCTAssertEqual(result.droidSessionBinding?.updatedCount, 1)
        XCTAssertEqual(result.droidSessionBinding?.warnings, [])
        let current = try await manager.status()
        XCTAssertEqual(current.defaultAccountID(for: .droid), second.id)
        XCTAssertEqual(try Data(contentsOf: original), Data(String(decoding: originalBytes, as: UTF8.self)
            .replacingOccurrences(of: "\"synthetic-source\"", with: "\"synthetic-target\"").utf8))
        let repeated = try await manager.switchDefault(to: second.id)
        XCTAssertNil(repeated.droidSessionBinding, "Selecting the same account does not create a login event.")
        let native = testPaths.droidHome.appending(path: "sessions/-native")
        XCTAssertFalse(CoreSupport.entryExists(native), "The disposable organization probe left files or folders behind.")
    }

    private var bindingStateURL: URL { paths.applicationSupport.appending(path: "droid-session-binding-state.json") }

    private func expireBindingRetry(expectedDelay: Int) throws {
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bindingStateURL)) as? [String: Any])
        XCTAssertEqual(state["retryDelay"] as? Int, expectedDelay)
        let formatter = ISO8601DateFormatter()
        let deadline = try XCTUnwrap(formatter.date(from: try XCTUnwrap(state["retryAt"] as? String)))
        XCTAssertEqual(deadline.timeIntervalSinceNow, Double(expectedDelay), accuracy: 10)
        state["retryAt"] = formatter.string(from: Date(timeIntervalSince1970: 0))
        try CoreSupport.atomicWrite(JSONSerialization.data(withJSONObject: state), to: bindingStateURL, fileManager: fm)
    }

    func testDeferredConversationBindingWaitsForItsOwnDeadline() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        conditions.running = true
        let switched = try await manager.switchDefault(to: target.id, allowRunningDroid: true)
        XCTAssertEqual(switched.droidSessionBinding?.pending, true)
        XCTAssertEqual(switched.droidSessionBinding?.failedCount, 0)
        XCTAssertEqual(try Data(contentsOf: original), before)
        let log = try String(contentsOf: manager.eventLog.fileURL, encoding: .utf8)
        XCTAssertTrue(log.contains(#""event":"writer_active""#))
        conditions.running = false

        _ = try await manager.refreshAccounts(includeDiscoveries: false)
        XCTAssertEqual(try Data(contentsOf: original), before)
        try expireBindingRetry(expectedDelay: 300)
        _ = try await manager.refreshDroidConversationBinding()

        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
        let attempts = conditions.attempts
        _ = try await manager.status()
        XCTAssertEqual(conditions.attempts, attempts, "Reading status must not start Droid or change sessions.")
    }

    func testConversationBindingWaitsQuietlyWhileTheDroidLoginIsEnded() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions, reader: DroidLoginReader(keyProvider: SyntheticKey()))
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        conditions.running = true
        _ = try await manager.switchDefault(to: target.id, allowRunningDroid: true)
        conditions.running = false
        try expireBindingRetry(expectedDelay: 300)
        let live = paths.droidHome.appending(path: "auth.v2.loginkeychain")
        let queued = try Data(contentsOf: live)
        try CoreSupport.atomicWrite(Data(try sealedLogin(subject: "user_ended").utf8), to: live, fileManager: fm)
        let state = try Data(contentsOf: bindingStateURL)
        let attempts = conditions.attempts

        let report = try await manager.refreshDroidConversationBinding()

        XCTAssertNil(report, "An ended login is not a failure to report.")
        XCTAssertEqual(conditions.attempts, attempts, "An ended login must not start Droid.")
        XCTAssertEqual(try Data(contentsOf: bindingStateURL), state, "Waiting must not spend the retry.")
        let due = try await manager.droidConversationBindingIsDue()
        XCTAssertTrue(due)
        XCTAssertEqual(try Data(contentsOf: original), before)

        try CoreSupport.atomicWrite(queued, to: live, fileManager: fm)
        _ = try await manager.refreshDroidConversationBinding()
        XCTAssertGreaterThan(conditions.attempts, attempts)
        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
    }

    func testFailedConversationBindingBacksOffAcrossRestartsAndStopsAfterSuccess() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        conditions.failInitialization = true
        _ = try await manager.switchDefault(to: target.id)
        XCTAssertEqual(try Data(contentsOf: original), before)
        let restarted = try bindingManager(conditions)
        let failedAttempts = conditions.attempts
        _ = try await restarted.refreshAccounts(includeDiscoveries: false)
        XCTAssertEqual(conditions.attempts, failedAttempts)
        for delay in [300, 600, 1200, 2400, 4800, 9600, 19200, 21600] {
            try expireBindingRetry(expectedDelay: delay)
            _ = try await restarted.refreshDroidConversationBinding()
        }
        conditions.failInitialization = false
        try expireBindingRetry(expectedDelay: 21600)
        _ = try await restarted.refreshDroidConversationBinding()
        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
        let attempts = conditions.attempts
        let finished = try bindingManager(conditions)
        let due = try await finished.droidConversationBindingIsDue()
        XCTAssertFalse(due)
        _ = try await finished.refreshAccounts(includeDiscoveries: false)
        let repeated = try await finished.refreshDroidConversationBinding()
        XCTAssertNil(repeated)
        XCTAssertEqual(conditions.attempts, attempts, "Completed cadence checks must not start another native probe.")
    }

    func testRefreshRecognizesAnExternalSwitchToAnAlreadySavedDroidAccount() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        try writeLogin(paths.droidHome, value: "synthetic-login-B")

        let refreshed = try await manager.refreshAccounts(includeDiscoveries: false)

        XCTAssertEqual(refreshed.status.defaultAccountID(for: .droid), target.id)
        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
    }

    func testRefreshBindsConversationsAfterImportingANewExternalDroidLogin() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let first = try await manager.importDroidAccount(name: "Personal")
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        try doctor("w***@example.test")
        try writeLogin(paths.droidHome, value: "synthetic-login-B")

        let refreshed = try await manager.refreshAccounts(includeDiscoveries: false)

        XCTAssertNotEqual(refreshed.status.defaultAccountID(for: .droid), first.id)
        XCTAssertEqual(refreshed.status.accounts.filter { $0.identity.providerID == .droid }.count, 2)
        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
    }

    func testDefaultDroidSignInRefreshQueuesConversationBinding() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let target = try await manager.importDroidAccount(name: "Personal")
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        let login = try await manager.startAccountLogin(accountID: target.id, confirmDroidAccount: true)
        _ = try await manager.run(login.launchSpec)
        _ = try await manager.checkAccountLogin(id: login.session.id)

        _ = try await manager.refreshAccounts(includeDiscoveries: false)

        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
    }

    func testRecoveredDroidSwitchRetriesConversationBindingOnRefresh() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        let interrupted = try bindingManager(conditions, fault: .afterRegistryCommit)
        do { _ = try await interrupted.switchDefault(to: target.id); XCTFail("Expected the synthetic interruption") }
        catch Interrupted.fault {}
        let restarted = try bindingManager(conditions)
        _ = try await restarted.recover()

        _ = try await restarted.refreshAccounts(includeDiscoveries: false)

        XCTAssertEqual(try Data(contentsOf: original), boundToTarget(before))
    }

    func testFinishedAndLegacyEmptyStateIgnoreRefreshRestartAndOpaqueCredentialRotation() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        _ = try await manager.importDroidAccount(name: "Personal")
        let original = try writeConversation()
        let bytes = try Data(contentsOf: original)
        let attempts = conditions.attempts
        _ = try await manager.refreshAccounts(includeDiscoveries: false)
        try CoreSupport.atomicWrite(Data("{}".utf8), to: bindingStateURL, fileManager: fm)
        let restarted = try bindingManager(conditions)
        try writeLogin(paths.droidHome, value: "synthetic-login-A-refreshed")
        _ = try await restarted.refreshAccounts(includeDiscoveries: false)
        let due = try await restarted.droidConversationBindingIsDue()
        let cadence = try await restarted.refreshDroidConversationBinding()
        XCTAssertFalse(due)
        XCTAssertNil(cadence)
        XCTAssertEqual(conditions.attempts, attempts)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testChangedCredentialsRetireTheStalePendingEventWithoutASecondProbe() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        conditions.rotateNextInitialization = true

        let switched = try await manager.switchDefault(to: target.id)

        XCTAssertEqual(switched.droidSessionBinding?.pending, true)
        XCTAssertEqual(try Data(contentsOf: original), before)
        let live = paths.droidHome.appending(path: "auth.v2.loginkeychain")
        let refreshed = Data("synthetic-login-B-refreshed".utf8)
        XCTAssertEqual(try Data(contentsOf: live), refreshed)
        let probeFiles = (try? fm.contentsOfDirectory(atPath: paths.droidHome.appending(path: "sessions/-native").path)) ?? []
        XCTAssertFalse(probeFiles.contains { $0.hasSuffix(".jsonl") })

        let attempts = conditions.attempts
        try expireBindingRetry(expectedDelay: 300)
        let retried = try await manager.refreshDroidConversationBinding()

        XCTAssertEqual(retried?.pending, false)
        XCTAssertEqual(conditions.attempts, attempts)
        XCTAssertEqual(try Data(contentsOf: original), before)
        XCTAssertEqual(try Data(contentsOf: live), refreshed)
    }

    private func writeBindingJournal(for file: URL) throws -> URL {
        let journal = paths.applicationSupport.appending(path: "droid-session-binding/pending.json")
        let entry: [String: Any] = [
            "path": "-original/\(file.lastPathComponent)", "temporary": ".switch-bind-synthetic.tmp",
            "originalHeader": "", "newHeader": "", "originalDigest": CoreSupport.digest(try Data(contentsOf: file)),
            "modified": 0, "permissions": 384
        ]
        try CoreSupport.atomicWrite(JSONSerialization.data(withJSONObject: entry), to: journal, fileManager: fm)
        return journal
    }

    func testLegacyEmptyStateRecoversOnlyItsJournalAndBacksOffWhileBusy() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let account = try await manager.importDroidAccount(name: "Personal")
        let file = try writeConversation()
        let original = try Data(contentsOf: file)
        let journal = try writeBindingJournal(for: file)
        try CoreSupport.atomicWrite(Data("{}".utf8), to: bindingStateURL, fileManager: fm)
        conditions.running = true
        let busy = try await manager.refreshDroidConversationBinding()
        XCTAssertEqual(busy?.pending, true)
        XCTAssertTrue(CoreSupport.entryExists(journal))
        conditions.running = false
        do {
            _ = try await manager.activateAndRun(accountID: account.id, arguments: ["--resume", file.deletingPathExtension().lastPathComponent])
            XCTFail("An interrupted update must block resume during its retry delay.")
        } catch let error as AIManagerError {
            guard case .operationFailed(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("Droid was not started"))
        }
        XCTAssertTrue(CoreSupport.entryExists(journal))
        try expireBindingRetry(expectedDelay: 300)

        let recovered = try await manager.refreshDroidConversationBinding()
        let due = try await manager.droidConversationBindingIsDue()
        XCTAssertEqual(recovered?.failedCount, 0)
        XCTAssertFalse(CoreSupport.entryExists(journal))
        XCTAssertFalse(due)
        XCTAssertEqual(conditions.attempts, 0)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testMissingSessionRootKeepsJournalPendingDespiteCompletedStateOrNewLogin() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, second) = try await accounts(manager)
        let file = try writeConversation()
        let journal = try writeBindingJournal(for: file)
        try fm.moveItem(at: paths.droidHome.appending(path: "sessions"), to: root.appending(path: "offline-sessions"))

        let due = try await manager.droidConversationBindingIsDue()
        XCTAssertTrue(due, "A completed login marker must not hide an orphaned journal.")
        let orphan = try await manager.refreshDroidConversationBinding()
        XCTAssertEqual(orphan?.pending, true)
        XCTAssertEqual(orphan?.failedCount, 1)
        let switched = try await manager.switchDefault(to: second.id)
        XCTAssertEqual(switched.droidSessionBinding?.pending, true)
        XCTAssertEqual(switched.droidSessionBinding?.failedCount, 1)
        XCTAssertTrue(CoreSupport.entryExists(journal))
        XCTAssertEqual(conditions.attempts, 0)
    }

    func testRetiringStaleLoginStillBlocksResumeWhenItsJournalExists() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, second) = try await accounts(manager)
        conditions.running = true
        _ = try await manager.switchDefault(to: second.id, allowRunningDroid: true)
        conditions.running = false
        let file = try writeConversation()
        let journal = try writeBindingJournal(for: file)
        try writeLogin(paths.droidHome, value: "another-synthetic-login")
        try expireBindingRetry(expectedDelay: 300)

        do {
            _ = try await manager.activateAndRun(accountID: second.id, arguments: ["--resume", file.deletingPathExtension().lastPathComponent])
            XCTFail("Retiring a stale job must not authorize resuming with an outstanding journal.")
        } catch let error as AIManagerError {
            guard case .operationFailed(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(message.contains("Droid was not started"))
        }
        XCTAssertTrue(CoreSupport.entryExists(journal))
        XCTAssertEqual(conditions.attempts, 0)
    }

    func testRollbackRestoresPreviousDroidConversationJobAndItsDeadline() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (first, second) = try await accounts(manager)
        conditions.running = true
        let switched = try await manager.switchDefault(to: second.id, allowRunningDroid: true)
        XCTAssertEqual(switched.droidSessionBinding?.pending, true)
        let previous = try Data(contentsOf: bindingStateURL)
        conditions.running = false
        let interrupted = try bindingManager(conditions, fault: .afterDefaultCredentialPublication)
        do {
            _ = try await interrupted.switchDefault(to: first.id)
            XCTFail("Expected the synthetic publication interruption")
        } catch Interrupted.fault {}

        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.first?.outcome, .rolledBack)
        XCTAssertEqual(try Data(contentsOf: bindingStateURL), previous)
        let due = try await manager.droidConversationBindingIsDue()
        XCTAssertFalse(due)
    }

    func testUnsafeConversationStateCannotRedirectWritesOrChangeLiveAuth() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let state = paths.applicationSupport.appending(path: "droid-session-binding-state.json")
        if fm.fileExists(atPath: state.path) { try fm.removeItem(at: state) }
        let outside = root.appending(path: "untouched-state.json")
        let outsideBytes = Data("{}".utf8)
        try outsideBytes.write(to: outside)
        try fm.createSymbolicLink(at: state, withDestinationURL: outside)
        let live = paths.droidHome.appending(path: "auth.v2.loginkeychain")
        let before = try Data(contentsOf: live)

        do { _ = try await manager.switchDefault(to: target.id); XCTFail("Expected unsafe state to block authentication publication") }
        catch let error as AIManagerError {
            guard case .unsafePath = error else { return XCTFail("Unexpected error: \(error)") }
        }

        XCTAssertEqual(try Data(contentsOf: outside), outsideBytes)
        XCTAssertEqual(try Data(contentsOf: live), before)
        try fm.removeItem(at: state)
        XCTAssertEqual(mkfifo(state.path, mode_t(0o600)), 0)
        do { _ = try await manager.refreshDroidConversationBinding(); XCTFail("Expected a FIFO state file to fail without waiting for a writer") }
        catch let error as AIManagerError {
            guard case .unsafePath = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: live), before)
    }

    func testConversationStateFailureAfterAuthCommitStillReportsTheSelectedAccount() async throws {
        let conditions = BindingConditions()
        let manager = try bindingManager(conditions)
        let (_, target) = try await accounts(manager)
        let original = try writeConversation()
        let originalBytes = try Data(contentsOf: original)
        let testPaths = try XCTUnwrap(paths)
        let state = testPaths.applicationSupport.appending(path: "droid-session-binding-state.json")
        let corruptBytes = Data("synthetic invalid state".utf8)
        let interrupted = try AccountManager(paths: testPaths, writerCheck: { _ in .inactive },
            faultInjector: { point in
                if point == .afterRegistryCommit {
                    try CoreSupport.atomicWrite(corruptBytes, to: state, fileManager: .default)
                }
            }, droidProcessLister: { [] })

        let result = try await interrupted.switchDefault(to: target.id)

        XCTAssertEqual(result.accountID, target.id)
        XCTAssertEqual(result.droidSessionBinding?.pending, true)
        XCTAssertEqual(result.droidSessionBinding?.failedCount, 1)
        let status = try await interrupted.status()
        XCTAssertEqual(status.defaultAccountID(for: .droid), target.id)
        XCTAssertEqual(try Data(contentsOf: testPaths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        XCTAssertEqual(try Data(contentsOf: state), corruptBytes)
    }

    func testConversationBindingFailureDoesNotMisreportTheAccountSwitch() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive },
            droidProcessLister: { [] }, droidSessionInitializer: { _, _, _ in
                throw AIManagerError.operationFailed("Synthetic initialization failure")
            })
        let (_, second) = try await accounts(manager)
        let original = try writeConversation()
        let before = try Data(contentsOf: original)
        let result = try await manager.switchDefault(to: second.id)
        XCTAssertEqual(result.accountID, second.id)
        XCTAssertEqual(result.droidSessionBinding?.updatedCount, 0)
        XCTAssertFalse(result.droidSessionBinding?.warnings.isEmpty ?? true)
        let current = try await manager.status()
        XCTAssertEqual(current.defaultAccountID(for: .droid), second.id)
        XCTAssertEqual(try Data(contentsOf: original), before)
    }

    func testResumeDoesNotLaunchWhenConversationBindingFailsButKeepsTheSelectedAccount() async throws {
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive },
            droidProcessLister: { [] }, droidSessionInitializer: { _, _, _ in
                throw AIManagerError.operationFailed("Synthetic initialization failure")
            })
        let (_, second) = try await accounts(manager)
        let original = try writeConversation()
        let originalBytes = try Data(contentsOf: original)
        let marker = paths.droidHome.deletingLastPathComponent().appending(path: "resume-launch-marker")
        // Rewrites the script behind the executable the manager already holds.
        try TestCLI.write("#!/bin/sh\nprintf launched > \"$FACTORY_HOME_OVERRIDE/resume-launch-marker\"\n",
                          to: root.appending(path: "fake-droid"), permissions: 0o700)
        let id = original.deletingPathExtension().lastPathComponent

        for arguments in [["--resume", id], ["--resume=\(id)"]] {
            do {
                _ = try await manager.activateAndRun(accountID: second.id, arguments: arguments)
                XCTFail("A failed conversation update must stop the requested resume.")
            } catch let error as AIManagerError {
                guard case .operationFailed(let message) = error else { return XCTFail("Unexpected error: \(error)") }
                XCTAssertTrue(message.contains("account was switched"))
                XCTAssertTrue(message.contains("conversations could not be updated"))
                XCTAssertTrue(message.contains("Droid was not started"))
            }
            let status = try await manager.status()
            XCTAssertEqual(status.defaultAccountID(for: .droid), second.id)
            XCTAssertFalse(CoreSupport.entryExists(marker))
            XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        }

        let exit = try await manager.activateAndRun(accountID: second.id)
        XCTAssertEqual(exit, 0, "A new session does not depend on old conversation binding.")
        XCTAssertTrue(CoreSupport.entryExists(marker))
    }

    private func writeConversation() throws -> URL {
        let id = UUID()
        let file = paths.droidHome.appending(path: "sessions/-original/\(id.uuidString).jsonl")
        try CoreSupport.privateDirectory(file.deletingLastPathComponent(), fileManager: fm)
        let header: [String: Any] = ["type": "session_start", "id": id.uuidString,
            "cwd": root.path, "title": "Synthetic conversation", "organizationId": "synthetic-source"]
        let message: [String: Any] = ["type": "message", "id": UUID().uuidString,
            "message": ["role": "user", "content": [["type": "text", "text": "Keep this full prompt."]]]]
        var data = try JSONSerialization.data(withJSONObject: header)
        data.append(0x0A)
        data.append(try JSONSerialization.data(withJSONObject: message))
        data.append(0x0A)
        try CoreSupport.atomicWrite(data, to: file, fileManager: fm)
        return file
    }

    func testWriteLockMatchesDroidOwnerProtocolAndRefusesCompetingWriter() throws {
        let adapter = DroidProviderAdapter(fileManager: fm)
        try adapter.withWriteLock(home: paths.droidHome) {
            let lock = paths.droidHome.appending(path: "auth.v2.write.lock")
            let owner = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: lock.appending(path: "owner.json"))) as? [String: Any])
            XCTAssertEqual(owner["pid"] as? Int, Int(getpid()))
            XCTAssertNotNil(owner["token"] as? String)
            XCTAssertThrowsError(try adapter.withWriteLock(home: paths.droidHome) {}) { XCTAssertEqual($0 as? DroidAccountError, .writeLockBusy) }
        }
        XCTAssertFalse(CoreSupport.entryExists(paths.droidHome.appending(path: "auth.v2.write.lock")))
        try CoreSupport.privateDirectory(paths.droidHome.appending(path: "auth.v2.write.lock.reclaim"), fileManager: fm)
        XCTAssertThrowsError(try adapter.withWriteLock(home: paths.droidHome) {})
    }

    func testRecoveryRollsBackPartialSwitchAfterPublicationFault() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        try writeLogin(paths.droidHome, value: "rotated-A", fallback: true)
        let broken = try self.manager(fault: .afterDefaultCredentialPublication)
        do { _ = try await broken.switchDefault(to: second.id); XCTFail("fault did not fire") } catch Interrupted.fault {}
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.first?.outcome, .rolledBack)
        XCTAssertEqual(try DroidProviderAdapter(fileManager: fm).files(in: paths.droidHome)["auth.v2.file"], Data("rotated-A".utf8))
        let status = try await manager.status()
        XCTAssertEqual(status.defaultAccountID(for: .droid), first.id)
        XCTAssertTrue(status.pendingRecovery.isEmpty)
    }

    func testRecoveryFinalizesCommittedSwitchWithRemovedFiles() async throws {
        let manager = try manager()
        let (_, second) = try await accounts(manager)
        try writeLogin(paths.droidHome, value: "rotated-A", fallback: true)
        let broken = try self.manager(fault: .afterRegistryCommit)
        do { _ = try await broken.switchDefault(to: second.id); XCTFail("fault did not fire") } catch Interrupted.fault {}
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.first?.outcome, .completed)
        let status = try await manager.status()
        XCTAssertEqual(status.defaultAccountID(for: .droid), second.id)
        XCTAssertTrue(status.pendingRecovery.isEmpty)
    }

    func testRecoveryRollsBackInterruptedOutgoingCapture() async throws {
        let manager = try manager()
        let (_, second) = try await accounts(manager)
        let broken = try self.manager(fault: .afterTemporaryCopy)
        do { _ = try await broken.switchDefault(to: second.id); XCTFail("fault did not fire") } catch Interrupted.fault {}
        let results = try await manager.recover()
        XCTAssertEqual(results.first?.outcome, .rolledBack)
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
    }

    func testRunningAppGuardIsTypedAndDoesNotChangeAnyFiles() async throws {
        let manager = try manager()
        let (_, second) = try await accounts(manager)
        let process = DroidProcess(pid: 42, bundleID: "com.electron.factory", home: paths.droidHome)
        let guarded = try self.manager(processes: [process])
        do { _ = try await guarded.switchDefault(to: second.id); XCTFail("guard was skipped") }
        catch let error as DroidAccountError { XCTAssertEqual(error, .running([process])) }
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        _ = try await guarded.switchDefault(to: second.id, allowRunningDroid: true)
        let unrelated = try self.manager(processes: [.init(pid: 43, home: root.appending(path: "other/.factory"))])
        _ = try await unrelated.switchDefault(to: second.id)
    }

    func testOnlyOneLoginAtATimeIncludingAfterRestartAndCancellation() async throws {
        let manager = try manager()
        let first = try await manager.startAccountLogin(providerID: .droid)
        XCTAssertTrue(first.opensInTerminal)
        XCTAssertEqual(first.launchSpec.executable, paths.droidExecutable)
        XCTAssertNotEqual(first.launchSpec.environment["FACTORY_HOME_OVERRIDE"], paths.droidHome.deletingLastPathComponent().path)
        let restarted = try self.manager()
        do { _ = try await restarted.startAccountLogin(providerID: .droid); XCTFail("duplicate login") }
        catch let error as DroidAccountError { XCTAssertEqual(error, .loginInProgress) }
        try await manager.cancelAccountLogin(id: first.session.id)
        _ = try await restarted.startAccountLogin(providerID: .droid)
    }

    func testLoginRefusedWithoutExistingFactoryLogin() async throws {
        try fm.removeItem(at: paths.droidHome.appending(path: "auth.v2.loginkeychain"))
        let manager = try manager()
        do { _ = try await manager.startAccountLogin(providerID: .droid); XCTFail("must refuse") }
        catch let error as DroidAccountError { XCTAssertEqual(error, .existingLoginRequired) }
        let snapshot = try await manager.refreshAccounts(includeDiscoveries: false)
        XCTAssertTrue(snapshot.pendingLoginSessions.isEmpty)
    }

    func testAccountScopedSignInRequiresNamedConfirmationAndPreservesOtherAccounts() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        do { _ = try await manager.startAccountLogin(accountID: first.id); XCTFail("confirmation required") }
        catch let error as DroidAccountError { XCTAssertEqual(error, .confirmSignIn("Personal")) }
        let before = try Data(contentsOf: second.credentialFile.appending(path: "auth.v2.loginkeychain"))
        let start = try await manager.startAccountLogin(accountID: first.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        let check = try await manager.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(check.account?.id, first.id)
        XCTAssertEqual(check.account?.identity.accountID, "Personal")
        XCTAssertEqual(try Data(contentsOf: second.credentialFile.appending(path: "auth.v2.loginkeychain")), before)
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
        _ = try await manager.switchDefault(to: first.id)
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
    }

    func testRejectsSymlinkAndIncompleteFallbackWithoutReadingTargets() async throws {
        let login = paths.droidHome.appending(path: "auth.v2.loginkeychain")
        try fm.removeItem(at: login)
        try fm.createSymbolicLink(at: login, withDestinationURL: root.appending(path: "do-not-read"))
        let manager = try manager()
        do { _ = try await manager.importDroidAccount(name: "Unsafe"); XCTFail("symlink accepted") } catch AIManagerError.credentialConflict {}
        try fm.removeItem(at: login)
        try CoreSupport.atomicWrite(Data("incomplete".utf8), to: paths.droidHome.appending(path: "auth.v2.file"), fileManager: fm)
        do { _ = try await manager.importDroidAccount(name: "Unsafe"); XCTFail("missing key accepted") } catch AIManagerError.credentialConflict {}
    }

    func testUsageAPIKeyWinsOverUnreadableLoginAndReusesFactoryProvider() async throws {
        let factory = ProviderSpec(id: "factory", name: "Factory", usage: { credential in
            XCTAssertEqual(try credential.require("apiKey"), "synthetic-usage-key")
            XCTAssertTrue(credential.files.isEmpty)
            return ProviderUsage(windows: [.init(id: "session", title: "5-hour", usedPercent: 25)])
        })
        let manager = try AccountManager(paths: paths, writerCheck: { _ in .inactive },
                                         providerSpecs: [factory], droidProcessLister: { [] })
        let account = try await manager.importDroidAccount(name: "Usage test")
        do { _ = try await manager.readProviderUsage(accountID: account.id); XCTFail("usage without key") }
        catch DroidLoginError.invalidLogin {}
        try await manager.setDroidUsageAPIKey(accountID: account.id, apiKey: "synthetic-usage-key")
        let usage = try await manager.readProviderUsage(accountID: account.id)
        XCTAssertEqual(usage.windows.first?.usedPercent, 25)
        try await manager.setDroidUsageAPIKey(accountID: account.id, apiKey: "")
        XCTAssertFalse(CoreSupport.entryExists(paths.applicationSupport.appending(path: "droid-usage/\(account.id.uuidString).json")))
    }

    func testHasDroidUsageAPIKeyTracksSavedKey() async throws {
        let manager = try manager()
        let account = try await manager.importDroidAccount(name: "Key state")
        var saved = await manager.hasDroidUsageAPIKey(accountID: account.id)
        XCTAssertFalse(saved)
        try await manager.setDroidUsageAPIKey(accountID: account.id, apiKey: "synthetic-usage-key")
        saved = await manager.hasDroidUsageAPIKey(accountID: account.id)
        XCTAssertTrue(saved)
        try await manager.setDroidUsageAPIKey(accountID: account.id, apiKey: "")
        saved = await manager.hasDroidUsageAPIKey(accountID: account.id)
        XCTAssertFalse(saved)
    }

    func testEnvironmentAppendsFactoryDirectoryAndKeepsIsolation() {
        let home = root.appending(path: "isolated")
        let isolated = ManagerPaths.environment(["AI_MANAGER_ROOT": home.path, "FACTORY_HOME_OVERRIDE": home.path])
        XCTAssertEqual(isolated.droidHome, home.appending(path: ".factory"))
        let rejected = ManagerPaths.environment(["AI_MANAGER_ROOT": home.path, "FACTORY_HOME_OVERRIDE": "/outside-test-home"])
        XCTAssertEqual(rejected.droidHome, home.appending(path: ".factory"))
    }

    func testLoginPollWaitsForDroidWriterLock() async throws {
        let manager = try manager()
        let start = try await manager.startAccountLogin(providerID: .droid)
        _ = try await manager.run(start.launchSpec)
        let home = URL(fileURLWithPath: try XCTUnwrap(start.launchSpec.environment["FACTORY_HOME_OVERRIDE"]))
            .appending(path: ".factory")
        let lock = home.appending(path: "auth.v2.write.lock")
        try CoreSupport.privateDirectory(lock, fileManager: fm)
        let waiting = try await manager.checkAccountLogin(id: start.session.id, droidName: "Work")
        XCTAssertEqual(waiting.state, .waitingForLogin)
        try fm.removeItem(at: lock)
        let completed = try await manager.checkAccountLogin(id: start.session.id, droidName: "Work")
        XCTAssertEqual(completed.state, .completed)
    }

    func testDefaultSignInRecoveryRestoresSavedAndLiveLoginTogether() async throws {
        let manager = try manager()
        let first = try await manager.importDroidAccount(name: "Personal")
        let start = try await manager.startAccountLogin(accountID: first.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        let broken = try self.manager(fault: .afterDefaultCredentialPublication)
        do { _ = try await broken.checkAccountLogin(id: start.session.id); XCTFail("fault did not fire") }
        catch Interrupted.fault {}
        let recovered = try await manager.recover()
        XCTAssertEqual(recovered.first?.outcome, .rolledBack)
        XCTAssertEqual(try Data(contentsOf: first.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        let checked = try await manager.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(checked.account?.id, first.id)
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
    }

    func testDefaultSignInGuardKeepsBothCopiesUntilConfirmed() async throws {
        let manager = try manager()
        let first = try await manager.importDroidAccount(name: "Personal")
        let start = try await manager.startAccountLogin(accountID: first.id, confirmDroidAccount: true)
        _ = try await manager.run(start.launchSpec)
        let process = DroidProcess(pid: 42)
        let guarded = try self.manager(processes: [process])
        do { _ = try await guarded.checkAccountLogin(id: start.session.id); XCTFail("guard was skipped") }
        catch let error as DroidAccountError { XCTAssertEqual(error, .running([process])) }
        XCTAssertEqual(try Data(contentsOf: first.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-A".utf8))
        let completed = try await guarded.checkAccountLogin(id: start.session.id, allowRunningDroid: true)
        XCTAssertEqual(completed.state, .completed)
    }

    func testNonDefaultSignInRefreshesOnlyItsSavedCopy() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        _ = try await manager.switchDefault(to: second.id)
        let start = try await manager.startAccountLogin(accountID: first.id, confirmDroidAccount: true)
        let home = URL(fileURLWithPath: try XCTUnwrap(start.launchSpec.environment["FACTORY_HOME_OVERRIDE"]))
            .appending(path: ".factory")
        try writeLogin(home, value: "refreshed-A")
        let completed = try await manager.checkAccountLogin(id: start.session.id)
        XCTAssertEqual(completed.account?.id, first.id)
        XCTAssertEqual(try Data(contentsOf: first.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("refreshed-A".utf8))
        XCTAssertEqual(try Data(contentsOf: second.credentialFile.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.droidHome.appending(path: "auth.v2.loginkeychain")), Data("synthetic-login-B".utf8))
    }

    // MARK: Missions

    /// A synthetic mission folder. `statuses` gives one feature each.
    @discardableResult
    private func mission(
        _ folder: String, created: Date, title: String? = "Synthetic plan", directory: String = "/tmp/synthetic-project",
        statuses: [String] = [], extra: [String: String] = [:]
    ) throws -> URL {
        let url = paths.droidHome.appending(path: "missions/\(folder)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let state: [String: Any] = ["missionId": "mis_\(folder)", "state": "paused", "workingDirectory": directory,
            "createdAt": stamp.string(from: created), "updatedAt": stamp.string(from: created), "futureKey": 1]
        try JSONSerialization.data(withJSONObject: state).write(to: url.appending(path: "state.json"))
        let features = statuses.enumerated().map { index, status -> [String: Any] in
            ["id": "feature-\(index)", "description": "Do thing \(index)", "status": status,
             "expectedBehavior": ["Behaves \(index)"], "milestone": "m1"]
        }
        try JSONSerialization.data(withJSONObject: ["features": features]).write(to: url.appending(path: "features.json"))
        if let title { try "intro\n# \(title)\n\nBody text.\n".write(to: url.appending(path: "mission.md"), atomically: true, encoding: .utf8) }
        for (name, text) in extra { try text.write(to: url.appending(path: name), atomically: true, encoding: .utf8) }
        return url
    }

    func testMissionReaderCountsTitleFallbackAndSkipsBrokenFolders() throws {
        let now = Date()
        try mission("aaaa1111", created: now.addingTimeInterval(-100), statuses: ["completed", "completed", "cancelled", "pending", "weird"])
        try mission("bbbb2222", created: now.addingTimeInterval(-50), title: nil, directory: "/tmp/my-project/app", statuses: ["completed"])
        let broken = try mission("cccc3333", created: now, statuses: ["pending"])
        try Data("{".utf8).write(to: broken.appending(path: "features.json"))
        let noState = paths.droidHome.appending(path: "missions/dddd4444")
        try fm.createDirectory(at: noState, withIntermediateDirectories: true)
        let list = DroidMissionReader.list(droidHome: paths.droidHome)
        XCTAssertEqual(list.map(\.id), ["bbbb2222", "aaaa1111"])
        let first = list[1]
        XCTAssertEqual([first.total, first.completed, first.cancelled, first.left], [5, 2, 1, 2])
        XCTAssertEqual(first.title, "Synthetic plan")
        XCTAssertEqual(first.missionID, "mis_aaaa1111")
        XCTAssertEqual(first.workingDirectory, "/tmp/synthetic-project")
        XCTAssertEqual(list[0].title, "app")
        XCTAssertEqual(list[0].left, 0)
        XCTAssertEqual(first.createdAt.timeIntervalSince1970, now.addingTimeInterval(-100).timeIntervalSince1970, accuracy: 0.01)
        XCTAssertTrue(DroidMissionReader.list(droidHome: root.appending(path: "none")).isEmpty)
    }

    func testMissionOwnersFirstSightRefreshAndChangeOutsideSwitch() {
        let (x, y) = (UUID(), UUID())
        let t = Date(timeIntervalSince1970: 1_000_000)
        func make(_ id: String, _ offset: TimeInterval) -> DroidMission {
            DroidMission(id: id, state: "", workingDirectory: "", createdAt: t.addingTimeInterval(offset),
                         updatedAt: t, title: id, total: 1, completed: 0, cancelled: 0)
        }
        let old = make("old", -10), new = make("new", 10)
        var owners = DroidMissionOwners()
        owners.refresh([old, new], defaultAccount: x, now: t)  // first sight: attributes nothing
        XCTAssertEqual(owners.activeSince, .init(account: x, since: t))
        XCTAssertTrue(owners.owners.isEmpty)
        owners.refresh([old, new], defaultAccount: x, now: t.addingTimeInterval(20))
        XCTAssertEqual(owners.owners, ["new": x])
        owners.refresh([old, new, make("later", 30)], defaultAccount: y, now: t.addingTimeInterval(40))  // changed outside Switch
        XCTAssertEqual(owners.owners, ["new": x])
        XCTAssertEqual(owners.activeSince, .init(account: y, since: t.addingTimeInterval(40)))
        owners.refresh([make("later", 30)], defaultAccount: nil, now: t.addingTimeInterval(50))
        XCTAssertEqual(owners.activeSince?.account, y)
    }

    func testMissionSwitchGivesOldAccountItsMissionsAndManualAndDeletedOwners() async throws {
        let manager = try manager()
        let (first, second) = try await accounts(manager)
        let now = Date()
        try mission("old00000", created: now.addingTimeInterval(-3_600), statuses: ["pending"])
        var list = try await manager.droidMissions()
        XCTAssertNil(list[0].owner)  // first sight: nothing before it is attributed
        try mission("one11111", created: now.addingTimeInterval(60), statuses: ["completed", "pending"])
        try mission("two22222", created: now.addingTimeInterval(120), statuses: ["completed"])
        // The switch gives the missions created under `first` to it, before `second` becomes active.
        let result = try await manager.switchDefault(to: second.id)
        try mission("new33333", created: now.addingTimeInterval(7_200), statuses: ["pending"])
        list = try await manager.droidMissions()
        XCTAssertEqual(list.map(\.id), ["new33333", "two22222", "one11111", "old00000"])
        XCTAssertEqual(list.map(\.owner), [second.id, first.id, first.id, nil])
        let stored = try Data(contentsOf: paths.applicationSupport.appending(path: "droid-missions.json"))
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        let mode = try fm.attributesOfItem(atPath: paths.applicationSupport.appending(path: "droid-missions.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        // The notice counts only missions with features left that the old account started.
        let unfinished = try await manager.unfinishedDroidMissions(after: result)
        XCTAssertEqual(unfinished, 1)
        XCTAssertEqual(DroidMissionReader.unfinishedNotice(count: 1, owner: "Personal"),
                       "1 unfinished Droid mission stays with Personal. Resume them from Accounts.")
        XCTAssertEqual(DroidMissionReader.unfinishedNotice(count: 2, owner: "Personal"),
                       "2 unfinished Droid missions stay with Personal. Resume them from Accounts.")
        // Switching to the account that is already the default posts nothing.
        let same = try await manager.switchDefault(to: second.id)
        let none = try await manager.unfinishedDroidMissions(after: same)
        XCTAssertEqual(none, 0)
        // Manual owner.
        try await manager.setDroidMissionOwner(folder: "old00000", accountID: second.id)
        list = try await manager.droidMissions()
        XCTAssertEqual(list.first { $0.id == "old00000" }?.owner, second.id)
        // An owner whose account was deleted reads as unknown.
        _ = try await manager.deleteAccount(accountID: first.id)
        list = try await manager.droidMissions()
        XCTAssertEqual(list.map(\.owner), [second.id, nil, nil, second.id])
    }

    func testMissionPlanListsDoneLeftAndNotes() async throws {
        let manager = try manager()
        _ = try await manager.importDroidAccount(name: "Personal")
        let url = try mission("plan1111", created: Date(), statuses: ["completed", "pending", "cancelled", "in_progress"],
                              extra: ["architecture.md": "arch", "validation-contract.md": "contract"])
        let planURL = try await manager.writeDroidMissionPlan(folder: "plan1111")
        XCTAssertTrue(planURL.path.hasPrefix(paths.applicationSupport.appending(path: "Launch/").path))
        let plan = try String(contentsOf: planURL, encoding: .utf8)
        XCTAssertTrue(plan.contains("started on another Factory account"))
        XCTAssertTrue(plan.contains("Body text."))
        let done = try XCTUnwrap(plan.range(of: "## Done (do not redo)"))
        let left = try XCTUnwrap(plan.range(of: "## Left"))
        let doneText = String(plan[done.upperBound..<left.lowerBound])
        let leftText = String(plan[left.upperBound...])
        XCTAssertTrue(doneText.contains("feature-0: Do thing 0"))
        XCTAssertFalse(doneText.contains("feature-1"))
        XCTAssertTrue(leftText.contains("feature-1: Do thing 1") && leftText.contains("feature-3: Do thing 3"))
        XCTAssertTrue(leftText.contains("- Behaves 1"))
        XCTAssertFalse(leftText.contains("feature-2"))
        XCTAssertTrue(leftText.contains(url.appending(path: "architecture.md").path))
        XCTAssertTrue(leftText.contains(url.appending(path: "validation-contract.md").path))
        do { _ = try await manager.writeDroidMissionPlan(folder: "../escape"); XCTFail("path escaped") } catch {}
    }
}
