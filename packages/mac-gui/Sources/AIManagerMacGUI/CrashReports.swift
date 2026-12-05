import Foundation
import IndieCrumbCore
import IndieCrumbCrash
import IndieCrumbCrashUI
import IndieCrumbUsage

/// After a crash, the next launch shows the report with a Send button. Nothing is sent unless the person
/// presses Send; closing the window deletes it. The same client sends the daily usage ping (version, macOS
/// version, Mac type, a random install id). The public ingest key comes from the `IndieCrumbKey` Info.plist
/// entry that packaging writes; a build without it sends nothing and shows no prompt.
@MainActor
enum CrashReports {
    private static var usage: Usage?

    static func start() {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "IndieCrumbKey") as? String,
              key.hasPrefix("ic_pub_") else { return }
        // No opt-out, like the update check. Switch is free, so the ping is never Pro.
        let core = IndieCrumb(endpoint: URL(string: "https://crumb.samhq.app")!, key: key, enabled: true)
        CrashAsk.start(CrashReporter(core), core: core)
        let usage = Usage(core)
        usage.countActivations()
        usage.start()
        self.usage = usage
    }
}
