import XCTest
import AIManagerCore
import SwitchAppModel

final class PrivacyTextTests: XCTestCase {
    func testPrivacyTextMatchesTheSpecTable() {
        let email = "ada@mail.co.uk"
        XCTAssertEqual(PrivacyText.display(email, .init()), "ada@mail")
        XCTAssertEqual(PrivacyText.display(email, .real), email)
        XCTAssertEqual(PrivacyText.display(email, .init(hideEmails: true)), "a••••@mail")
        XCTAssertEqual(PrivacyText.display(email, .init(hideEmails: true, showDomains: true)), "a••••@mail.co.uk")
        let fake = PrivacyText.display("Signed in as \(email).", .init(privacyMode: true))
        XCTAssertEqual(fake, "Signed in as \(PrivacyText.fakeEmail(seed: email)).")
        XCTAssertTrue(fake.hasSuffix("@example.com."))
        XCTAssertEqual(["ada@example.com", "user@sub.example.org", "user@co.uk", "user@localhost"].map(PrivacyText.abbreviated),
                       ["ada@example", "user@sub.example", "user@co", "user@localhost"])
        XCTAssertEqual(PrivacyText.mask("alice@"), "a••••@")
        XCTAssertEqual(PrivacyText.fakeName(seed: "org-1"), PrivacyText.fakeName(seed: "org-1"))
        let droid = AccountIdentity(providerID: .droid, email: "d@example.test", accountID: "org-1", authMode: .apiKey)
        XCTAssertEqual(PrivacyText.label(droid, .init(privacyMode: true)),
                       "\(PrivacyText.fakeName(seed: "org-1")) · \(PrivacyText.fakeEmail(seed: "org-1"))")
        XCTAssertEqual(PrivacyText.label(droid, .init(hideEmails: true)), "org-1 · d••••@example")
        let team = AccountIdentity(providerID: .droid, accountID: "Team@HQ", authMode: .apiKey)
        XCTAssertEqual(PrivacyText.label(team, .init(hideEmails: true)), "Team@HQ")
        let mailName = AccountIdentity(providerID: .droid, accountID: "ada@example.com", authMode: .apiKey)
        XCTAssertEqual(PrivacyText.label(mailName, .init(hideEmails: true)), "a••••@example")
    }

    func testLabelRules() {
        XCTAssertEqual(PrivacyText.label(.init(email: "a@example.test", authMode: .chatGPT), .real), "a@example.test")
        XCTAssertEqual(PrivacyText.label(.init(providerID: .droid, email: "d@example.test", accountID: "org-1",
                                              authMode: .apiKey), .real), "org-1 · d@example.test")
        XCTAssertEqual(PrivacyText.label(.init(providerID: .codex, userID: "user-12345", authMode: .chatGPT), .real),
                       "Unresolved account")
        XCTAssertEqual(PrivacyText.label(.init(providerID: .droid, userID: "user-12345", authMode: .apiKey), .real),
                       "\(ProviderID.droid.displayName) ···2345")
    }

    func testOwnerNameIsNotMasked() {
        var named = AccountIdentity(providerID: .codex, email: "ada.lovelace@example.com", authMode: .chatGPT)
        named.label = "team@example.com"
        let automatic = named.login
        for hide in [PrivacySettings(hideEmails: true), PrivacySettings(hideEmails: true, showDomains: true)] {
            XCTAssertEqual(PrivacyText.label(named, hide), "team@example.com")
            XCTAssertEqual(PrivacyText.label(automatic, hide), PrivacyText.display("ada.lovelace@example.com", hide))
            XCTAssertTrue(PrivacyText.label(automatic, hide).contains("••••"))
            XCTAssertEqual(PrivacyText.renameDraft(named, hide), "team@example.com")
            XCTAssertEqual(PrivacyText.renameDraft(automatic, hide), "")
        }
        XCTAssertEqual(PrivacyText.label(named, PrivacySettings(privacyMode: true)),
                       PrivacyText.fakeName(seed: "team@example.com"))
        XCTAssertEqual(PrivacyText.renameDraft(named, PrivacySettings(privacyMode: true)), "")
    }

    func testUnicodeEmailsAreMasked() {
        let hide = PrivacySettings(hideEmails: true, showDomains: true)
        XCTAssertEqual(PrivacyText.display("josé@example.com", hide), "j••••@example.com")
        XCTAssertEqual(PrivacyText.display("Signed in as ada@exämple.de.", hide), "Signed in as a••••@exämple.de.")
        XCTAssertFalse(PrivacyText.display("josé@example.com", PrivacySettings(privacyMode: true)).contains("josé"))
        XCTAssertEqual(PrivacyText.display("ada😀@example.com", hide), "a••••@example.com")
        XCTAssertEqual(PrivacyText.display(#"Signed in as "jane.doe"@example.com."#, hide), #"Signed in as "••••@example.com."#)
    }

    func testDroidRenameDraft() {
        let hide = PrivacySettings(hideEmails: true)
        for (name, draft) in [("Team@HQ", "Team@HQ"), ("Droid 1", "Droid 1"), ("ada@example.com", "")] {
            let droid = AccountIdentity(providerID: .droid, email: "a***@example.com", accountID: name, authMode: .chatGPT)
            XCTAssertEqual(PrivacyText.renameDraft(droid, hide), draft)
        }
    }
}
