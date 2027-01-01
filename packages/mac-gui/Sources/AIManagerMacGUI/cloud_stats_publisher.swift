import AIManagerCore
import Combine
import Foundation

@MainActor
final class CloudStatsPublisher {
    private static let key = ICloudStatsPreference.key
    private var observer: AnyCancellable?
    private var task: Task<Void, Never>?

    func start() {
        guard ManagerPaths.environment().isolationRoot == nil else { return }
        observer = DefaultsChanges.publisher(for: [Self.key]).sink { [weak self] in self?.configure() }
        configure()
    }

    func stop() {
        observer = nil
        task?.cancel()
        task = nil
    }

    private func configure() {
        task?.cancel()
        let defaults = UserDefaults.standard
        let key = Self.key
        let unavailable = ICloudStatsPreference.unavailableKey
        guard defaults.bool(forKey: key) else { return }
        let idKey = "statsDriveInstallation"
        let id = defaults.string(forKey: idKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(id.uuidString, forKey: idKey)
        task = Task.detached(priority: .utility) {
            let drive = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
            let support = ManagerPaths.environment().applicationSupport
            while !Task.isCancelled && UserDefaults.standard.bool(forKey: key) {
                do {
                    let ledger = try CodexUsageStatisticsCache(
                        databaseURL: support.appending(path: "cache/account-usage.sqlite"),
                        activityDatabaseURL: support.appending(path: "activity/daily.sqlite"))
                    let rows = try await ledger.usageRecords(from: "1970-01-01", through: "9999-12-31", provider: nil)
                    try Task.checkCancellation()
                    try CloudStats(records: rows).publish(to: drive, installation: id) {
                        UserDefaults.standard.bool(forKey: key)
                    }
                    UserDefaults.standard.set(false, forKey: unavailable)
                } catch is CancellationError {
                    return
                } catch {
                    UserDefaults.standard.set(true, forKey: unavailable)
                }
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
            }
        }
    }
}
