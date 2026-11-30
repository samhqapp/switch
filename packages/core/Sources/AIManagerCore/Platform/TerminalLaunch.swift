import Foundation

/// Environment keys written into the Mac app's sign-in command file.
public enum TerminalLaunch {
    public static func signInExportKeys(for provider: ProviderID) -> [String] {
        let catalog = ProviderCatalog.spec(provider)
        let profileKeys = catalog?.login == nil ? [] : [
            "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
        ]
        return ["HOME", "FACTORY_HOME_OVERRIDE", "FACTORY_DISABLE_KEYRING"] + profileKeys
            + (catalog?.files.compactMap(\.homeEnv) ?? [])
            + (catalog?.loginEnv.keys.sorted() ?? [])
    }
}
