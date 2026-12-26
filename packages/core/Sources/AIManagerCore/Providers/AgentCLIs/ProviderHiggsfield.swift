import Foundation

// Session contract: CodexBar 7f5c853b (MIT), copyright 2026 Peter Steinberger.
extension ProviderCatalog {
    private static let higgsfieldLogin = LiveFile(".config/higgsfield/credentials.json")
    private static let higgsfieldWorkspace = LiveFile(".config/higgsfield/config.json", key: "workspace_id")

    /// The higgsfield CLI owns the login and renews it. Switch only reads it, and has no sign-in command to run
    /// because a fresh login has no workspace selected yet.
    static let higgsfield = ProviderSpec(
        id: "higgsfield", name: "Higgsfield", style: .files,
        files: [higgsfieldLogin, higgsfieldWorkspace],
        dashboard: "https://higgsfield.ai/me/settings",
        identify: { HiggsfieldUsage.identity($0.json(higgsfieldLogin.id), workspace: $0.files[higgsfieldWorkspace.id]) },
        usage: { credential in
            let session = try HiggsfieldUsage.session(credential.json(higgsfieldLogin.id),
                                                      workspace: credential.files[higgsfieldWorkspace.id])
            return try await HiggsfieldUsage.fetch(session)
        })
}

enum HiggsfieldUsage {
    typealias Send = @Sendable (String, [String: String]) async throws -> HTTPResponse
    static let liveSend: Send = { try await HTTP.send($0, headers: $1) }
    static let signIn = "Run higgsfield auth login and select a workspace with higgsfield workspace set <id>."

    struct Session: Equatable {
        var token: String
        var workspace: String
    }

    /// The saved config member is a bare JSON string.
    private static func workspaceID(_ data: Data?) -> String? {
        data.flatMap { try? JSON(data: $0) }.flatMap { $0.raw as? String }
            .flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    private static func token(_ login: JSON?) -> String? {
        guard let token = login?["access_token"].raw as? String, !token.isEmpty,
              !token.contains(where: \.isWhitespace) else { return nil }
        return token
    }

    /// Workspace plus the user in the token when it is a JWT. Never the token itself, which the CLI renews.
    static func identity(_ login: JSON?, workspace: Data?) -> CredentialIdentity? {
        guard let token = token(login), let workspace = workspaceID(workspace) else { return nil }
        let user = Fmt.jwtClaims(token)?["sub"].string
        return CredentialIdentity(key: [workspace, user].compactMap { $0 }.joined(separator: ":"))
    }

    static func session(_ login: JSON?, workspace: Data?, now: Date = Date()) throws -> Session {
        guard let login, let token = token(login), login["token_type"].string?.lowercased() == "bearer",
              let expires = login["expires_at"].number, expires > now.timeIntervalSince1970,
              let workspace = workspaceID(workspace) else { throw ProviderError.unauthorized(signIn) }
        return Session(token: token, workspace: workspace)
    }

    static func fetch(_ session: Session, send: Send = liveSend) async throws -> ProviderUsage {
        var headers = HTTP.bearer(session.token)
        headers["hf-workspace-id"] = session.workspace
        let response = try await send("https://fnf-api-gw.higgsfield.ai/fnf/developer/v2alpha/account/balance", headers)
        try HTTP.check(response, rejected: signIn)
        guard response.status == 200 else {
            throw ProviderError.http(response.status, "Higgsfield returned an unexpected balance response.")
        }
        return try map(response.json())
    }

    /// `credits` is a credit amount, not money.
    static func map(_ json: JSON) throws -> ProviderUsage {
        guard let credits = json["credits"].number, credits >= 0 else {
            throw ProviderError.parse("Higgsfield returned an unrecognized balance response.")
        }
        return ProviderUsage(sections: [UsageSection("Credits", [UsageRow("Balance", Fmt.number(credits, digits: 2))])],
                             plan: json["subscription_plan_type"].raw as? String)
    }
}
