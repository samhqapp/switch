import AIManagerCore
import SwiftUI
import SwitchAppModel

private struct WarningList: View {
  let warnings: [String]
  let copy: ([String]) -> Void

  var body: some View {
    Group {
      HStack {
        Text("\(warnings.count) item\(warnings.count == 1 ? "" : "s") need attention")
          .aimText(.secondary)
        Spacer()
        WarningCopyButton(label: "Copy all warnings", showsTitle: true) { copy(warnings) }
      }
      ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
        HStack(alignment: .top, spacing: AIMTheme.sectionSpacing) {
          AIMIcon(name: .warning).aimFont(.body).foregroundStyle(AIMTheme.amber)
          Text(warning).aimText(.body).textSelection(.enabled)
          Spacer(minLength: 0)
        }
      }
    }
  }
}

struct AddAccountFlow: View {
  @ObservedObject var model: AccountViewModel
  @State private var grokAuthorizationCode = ""
  /// The generic provider whose credentials page is open, before any sign-in session exists.
  @State private var genericProviderID: ProviderID?
  /// The Done step's Name field, and the text it started with.
  @State private var accountName = ""
  @State private var draftName = ""
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var step: Int {
    if model.accountLoginState == .completed { return 3 }
    return model.accountLoginSession == nil && genericProviderID == nil ? 1 : 2
  }

  private var genericSpec: ProviderSpec? {
    model.accountLoginSession == nil ? genericProviderID.flatMap(ProviderCatalog.spec) : nil
  }

  private var stepLabels: [String] {
    ["Provider", genericSpec?.style == .secret ? "Credentials" : "Sign in", "Done"]
  }

  private var selectedProviderName: String {
    model.selectedProviderID.guiName
  }

  private func continueFromProvider() {
    let id = model.selectedProviderID
    if id == .droid {
      genericProviderID = id
    } else if !ProviderChoices.builtIn.contains(id), ProviderCatalog.spec(id) != nil {
      genericProviderID = id
    } else {
      Task { await model.startAccountLogin() }
    }
  }

  private var selectedIsDefault: Bool {
    guard let account = model.selectedAccount else { return false }
    return model.status?.isDefault(account) == true
  }

  private var hasGrokAuthorizationCode: Bool {
    !grokAuthorizationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func submitGrokAuthorizationCode() {
    let input = grokAuthorizationCode
    Task {
      if await model.submitGrokAuthorizationCode(input) {
        grokAuthorizationCode = ""
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      ImportHeader(
        title: step == 1 ? "Add Account"
          : (step == 2 ? (genericSpec?.style == .secret ? "Credentials" : "Sign In") : "Account Ready"))
      Group {
        switch step {
        case 1:
          ProviderChooserPage(model: model, step: step, onContinue: continueFromProvider)
        case 2:
          if let spec = genericSpec {
            if spec.style == .secret {
              SecretCredentialsPage(spec: spec, model: model) { genericProviderID = nil }
            } else {
              FilesCredentialsPage(spec: spec, model: model) { genericProviderID = nil }
            }
          } else {
            signInPage
          }
        default: completedPage
        }
      }
      .disabled(model.isBusy)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .environment(\.aimCancelSheet, { model.closeAccountModal() })
    #if AI_MANAGER_PREVIEW
    .onAppear {
      if let id = PreviewArguments.value("add-provider") {
        model.selectedProviderID = ProviderID(rawValue: id)
        genericProviderID = ProviderID(rawValue: id)
      }
    }
    #endif
    .overlay(alignment: .bottom) {
      if let error = model.displayedErrorMessage {
        AIMPanel {
          ErrorBar(message: error, copy: { model.copyWarnings([error]) }) {
            model.errorMessage = nil
          }
        }
        .padding(.horizontal, AIMTheme.pageMargin)
        .padding(.bottom, 52)
      } else if model.isBusy {
        HStack(spacing: AIMTheme.rowSpacing) {
          ProgressView().controlSize(.small)
          Text("Checking account…").aimText(.secondary)
        }
        .padding(.bottom, 58)
      }
    }
  }

  private var signInPage: some View {
    VStack(spacing: 0) {
      AIMSheetForm {
        Section("\(selectedProviderName) sign-in") {
          if model.selectedProviderID == .droid {
            // A new account name is typed input and stays real. An existing account's name is a label, so
            // Privacy mode shows the made-up name and locks the field.
            let namesExisting = model.signInAccountID != nil
            TextField("Account name", text: Binding(
              get: {
                namesExisting && EmailPrivacy.isPrivacyMode()
                  ? EmailPrivacy.fakeName(seed: model.droidAccountName) : model.droidAccountName
              },
              set: { model.droidAccountName = $0 }))
              .disabled(namesExisting)
              .help(namesExisting ? "Rename this account from its More menu on Accounts." : "")
              .accessibilityHint("Name this encrypted login, for example Droid personal.")
            if model.accountLoginSession == nil {
              SecureField("Factory API key (optional, for usage)", text: $model.droidAPIKey)
              HStack(spacing: AIMTheme.rowSpacing) {
                AIMButton(title: "Import current sign-in", tone: .primary, disabled: model.isBusy) {
                  Task { await model.importDroidAccount() }
                }
                AIMButton(title: "Sign in another account", disabled: model.isBusy) {
                  Task { await model.startAccountLogin() }
                }
              }
            }
            Text("Switch saves the encrypted login and checks Droid's masked email. Equal masks can belong to different people. Type /login in Terminal when adding another account.")
              .aimText(.secondary)
          }
          HStack(alignment: .top, spacing: AIMTheme.sectionSpacing) {
            AIMIcon(name: model.accountLoginState == .needsAttention ? .warning : .account)
              .aimFont(.section)
              .foregroundStyle(
                model.accountLoginState == .needsAttention ? AIMTheme.amber : AIMTheme.blue)
            VStack(alignment: .leading, spacing: 2) {
              Text("Finish signing in to \(selectedProviderName)").aimText(.section)
              Text(
                "Sign in through a private temporary home. The saved account becomes available to \(selectedProviderName) after you finish."
              )
              .aimText(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            }
          }
          if model.selectedProviderID == .grokBuild {
            SecureField(
              "Authorization code or callback URL", text: $grokAuthorizationCode,
              prompt: Text("Paste from the Grok browser page")
            )
            .privacySensitive()
            .focusedOnAppear()
            .onSubmit(submitGrokAuthorizationCode)
            .accessibilityHint(
              "Use this when the browser displays a code instead of returning to Switch.")
            LabeledContent {
              AIMButton(
                title: "Submit Code",
                disabled: model.isBusy || !hasGrokAuthorizationCode,
                action: submitGrokAuthorizationCode
              )
            } label: {
              Text("Switch sends this once to the waiting Grok CLI and does not save it.")
                .aimText(.secondary)
            }
          }
          Notice(
            text: model.displayedAccountLoginMessage
              ?? "Finish signing in to \(selectedProviderName), then return here and choose Check Now.",
            tone: model.accountLoginState == .needsAttention ? AIMTheme.amber : AIMTheme.blue
          )
          if model.accountLoginState == .credentialChoiceRequired {
            VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
              Text("This account is already saved with different access.").aimText(.body)
              HStack(spacing: AIMTheme.rowSpacing) {
                AIMButton(title: "Use new sign-in", tone: .primary) {
                  Task { await model.checkAccountLogin(credentialChoice: .useImported) }
                }
                AIMButton(title: "Keep saved access") {
                  Task { await model.checkAccountLogin(credentialChoice: .keepShared) }
                }
              }
            }
          } else {
            Text(ProviderChoices.builtIn.contains(model.selectedProviderID)
              ? "When the browser reports success, return to Switch and check the account."
              : "When the sign-in finishes in Terminal, return to Switch and check the account.")
              .aimText(.secondary)
          }
        }
      }

      ImportFooter(step: step, labels: ["Provider", "Sign in", "Done"], showsCancel: false) {
        EmptyView()
      } trailing: {
        // Cancel ends the sign-in session, not only the sheet.
        Button("Cancel") { Task { await model.cancelAccountLogin(); genericProviderID = nil } }
          .buttonStyle(AIMPushButtonStyle())
          .keyboardShortcut(.cancelAction)
        if model.accountLoginState != .credentialChoiceRequired {
          AIMButton(title: "Check Now", icon: .refresh, tone: .primary, disabled: model.accountLoginSession == nil) {
            Task { await model.checkAccountLogin() }
          }
          .keyboardShortcut(.defaultAction)
        }
      }
      .padding(AIMTheme.pageMargin)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .task(id: model.accountLoginSession?.id) {
      guard model.accountLoginSession?.providerID == .droid else { return }
      for _ in 0..<120 {
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        guard model.accountLoginSession?.providerID == .droid,
              model.accountLoginState == .waitingForLogin else { return }
        await model.checkAccountLogin()
        if model.errorMessage != nil { return }
      }
      model.accountLoginMessage = "Automatic checks stopped after ten minutes. Finish /login, then choose Check Now."
    }
  }

  private var completedPage: some View {
    VStack(spacing: 0) {
      AIMSheetForm {
        Section("Ready") {
          HStack(spacing: AIMTheme.rowSpacing) {
            AIMIcon(name: .success).aimFont(.section).foregroundStyle(AIMTheme.green)
            Text(model.addedAccount?.identity.accountLabel ?? "\(selectedProviderName) account")
              .aimText(.section)
          }
          if let account = model.addedAccount {
            TextField("Name", text: $accountName, prompt: Text("Automatic name"))
              .focusedOnAppear()
              .onSubmit(finish)
              .disabled(!model.canRename(account))
              .accessibilityHint("Name this account. Leave it as is to keep the automatic name.")
          }
          Text(model.displayedAccountLoginMessage ?? "The account is saved and ready to use.")
            .aimText(.secondary)
          Text(model.selectedProviderID == .codex
            ? "The account is ready for new Codex sessions. Shared settings and chats stay in place."
            : model.selectedProviderID == .claudeCode
              ? "The account is ready in its own Claude Code profile. Your usual Claude session stays in place."
              : model.selectedProviderID == .grokBuild
                ? "The account is ready in Grok Build. Its settings and sessions stay in the shared Grok home."
                : "The account is saved. Its usage appears in Switch, and Set as Default makes it the one that \(selectedProviderName) uses.")
            .aimText(.secondary)
          HStack(spacing: AIMTheme.rowSpacing) {
            DefaultAccountButton(isDefault: selectedIsDefault, disabled: model.isBusy, prominent: false) {
              Task { await model.switchDefault() }
            }
            if ProviderChoices.builtIn.contains(model.selectedProviderID) {
              AIMButton(
                title: AccountActionCopy.open(model.selectedProviderID),
                icon: .play,
                disabled: model.isBusy
              ) {
                Task { await model.openAccount() }
              }
            }
          }
        }
      }
      ImportFooter(step: step, labels: ["Provider", "Sign in", "Done"], showsCancel: false) {
        if let accountID = model.selectedAccountID {
          AIMButton(title: "Refresh usage", icon: .refresh, disabled: model.isBusy) {
            Task { await model.refreshAnyUsage(accountID: accountID) }
          }
        }
      } trailing: {
        AIMButton(title: "Done", tone: .primary, action: finish)
          .keyboardShortcut(.defaultAction)
      }
      .padding(AIMTheme.pageMargin)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .onChange(of: model.addedAccountID, initial: true) {
      draftName = model.addedAccount?.identity.renameDraft ?? ""
      accountName = draftName
    }
  }

  private func finish() {
    let (name, draft) = (accountName, draftName)
    Task { await model.finishAddedAccount(name: name, draft: draft) }
  }
}

struct ImportFlow: View {
  @ObservedObject var model: AccountViewModel
  var body: some View {
    VStack(spacing: 0) {
      ImportHeader(title: title)
      Group {
        if let result = model.importResult {
          ImportResultPage(result: result, model: model)
        } else if let plan = model.importPlan {
          ImportReviewPage(plan: plan, model: model)
        } else {
          SourcePage(model: model)
        }
      }
      .disabled(model.isBusy)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .environment(\.aimCancelSheet, { model.closeAccountModal() })
    .overlay(alignment: .bottom) {
      if let error = model.displayedErrorMessage {
        AIMPanel {
          ErrorBar(message: error, copy: { model.copyWarnings([error]) }) {
            model.errorMessage = nil
          }
        }
        .padding(.horizontal, AIMTheme.pageMargin)
        .padding(.bottom, 52)
      } else if model.isBusy {
        HStack(spacing: AIMTheme.rowSpacing) {
          ProgressView().controlSize(.small)
          Text("Working…").aimText(.secondary)
        }
        .padding(.bottom, 58)
      }
    }
  }
  private var step: Int { model.importResult != nil ? 3 : model.importPlan != nil ? 2 : 1 }
  private var title: String {
    step == 1 ? "Import Account" : step == 2 ? "Review Import" : "Import Result"
  }
}

/// The sheet title. Sheets have no close button: every step has its own Cancel.
private struct ImportHeader: View {
  let title: String

  var body: some View {
    Text(title)
      .aimText(.title)
      .lineLimit(1)
      .help(title)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding([.horizontal, .top], AIMTheme.pageMargin)
      .padding(.bottom, 4)
      .accessibilityAddTraits(.isHeader)
      .accessibilityIdentifier("import-modal-titlebar")
  }
}

/// The sheet's buttons and a small step indicator. The standard Cancel (Escape) closes the sheet.
struct ImportFooter<Leading: View, Trailing: View>: View {
  let step: Int
  var labels = ["Source", "Review", "Done"]
  var showsCancel = true
  @ViewBuilder var leading: Leading
  @ViewBuilder var trailing: Trailing
  @Environment(\.aimCancelSheet) private var cancel

  var body: some View {
    ZStack {
      HStack(spacing: 8) {
        leading
        Spacer(minLength: 16)
        if showsCancel {
          Button("Cancel", action: cancel).buttonStyle(AIMPushButtonStyle()).keyboardShortcut(.cancelAction)
        }
        trailing
      }
      ImportSteps(step: step, labels: labels)
        .allowsHitTesting(false)
    }
    .accessibilityIdentifier("import-modal-footer")
  }
}

private struct ImportSteps: View {
  let step: Int
  let labels: [String]
  var body: some View {
    let index = min(max(step, 1), labels.count) - 1
    Text("Step \(index + 1) of \(labels.count) · \(labels[index])")
      .aimText(.secondary)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Step \(step) of \(labels.count)")
      .accessibilityIdentifier("import-modal-steps")
  }
}

private struct SourcePage: View {
  @ObservedObject var model: AccountViewModel
  @Environment(\.isEnabled) private var isEnabled
  var body: some View {
    VStack(spacing: 0) {
      AIMSheetForm {
        Section {
          Text("Choose a provider and one of its data folders.").aimText(.secondary)
          AIMPopUp(options: [ProviderID.codex], selection: $model.selectedProviderID,
            accessibilityLabel: "Provider", label: { $0.guiName })
        }
        Section("Source") {
          if model.discoveries.isEmpty {
            Text("No Codex accounts found. Refresh or choose another folder.")
              .aimText(.secondary)
          }
          ForEach(model.discoveries, id: \.id) { source in
            let supported = source.support == .supportedChatGPT
            let selected = source.id == model.selectedSourceID
            Button {
              model.selectedSourceID = source.id
            } label: {
              HStack(alignment: .top, spacing: AIMTheme.sectionSpacing) {
                AIMIcon(name: .check).aimFont(.body)
                  .foregroundStyle(AIMTheme.passiveIcon)
                  .opacity(selected ? 1 : 0)
                VStack(alignment: .leading, spacing: 2) {
                  Text(source.identity?.displayName ?? source.support.label).aimText(.body)
                  AIMCopyablePath(path: source.path.path)
                  Text(
                    "\(source.settings.count) settings · \(source.history.activeTranscripts) active · \(source.history.archivedTranscripts) archived"
                  ).aimText(.secondary).monospacedDigit()
                  if let reason = source.inspectionError, !supported {
                    Text(reason).aimText(.secondary, tint: AIMTheme.amber)
                      .lineLimit(2)
                      .help(reason)
                  }
                }
                Spacer()
                Badge(
                  text: source.support.label,
                  tint: source.support == .supportedChatGPT ? AIMTheme.green : AIMTheme.amber
                )
              }
              .contentShape(Rectangle())
              .opacity(isEnabled && supported ? 1 : 0.58)
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(selected ? AIMTheme.rowHighlight : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(!supported)
            .help(source.inspectionError ?? source.path.path)
          }
        }
        Section("Import scope") {
          AIMPopUp(options: [ImportMode.authOnly, .full], selection: $model.importMode,
            accessibilityLabel: "Import scope",
            label: { $0 == .authOnly ? "Account access only" : "Account access, settings, and chats" })
          Text(
            model.importMode == .authOnly
              ? "Saves account access. Settings and chats stay in the current Codex home. The source stays unchanged."
              : "Reviews Codex-home conflicts and adds source chats to the merged library. Everything affected is backed up first."
          ).aimText(.secondary)
        }
      }
      ImportFooter(step: 1) {
        HStack(spacing: AIMTheme.rowSpacing) {
          AIMButton(title: "Choose Codex folder…", icon: .folder) {
            Task { await model.chooseSource() }
          }
          AIMIconButton(icon: .refresh, label: "Refresh sources") { Task { await model.discover() } }
        }
      } trailing: {
        AIMButton(
          title: "Review import", tone: .primary,
          disabled: model.selectedSourceID == nil
            || model.discoveries.first(where: { $0.id == model.selectedSourceID })?.support
              != .supportedChatGPT
        ) { Task { await model.reviewImport() } }
      }
      .padding(AIMTheme.pageMargin)
    }
    .frame(maxHeight: .infinity, alignment: .top)
  }
}

private struct ImportReviewPage: View {
  let plan: ImportPlan
  @ObservedObject var model: AccountViewModel
  private var complete: Bool {
    plan.conflicts.allSatisfy {
      model.conflictChoices[$0.relativePath] != nil
        && (model.conflictChoices[$0.relativePath] != .useImported || $0.externalTarget == nil
          || $0.externalTargetBytes != nil)
    }
  }
  var body: some View {
    VStack(spacing: 0) {
      AIMSheetForm {
        Section("Plan") {
          DetailRow(label: "Account", value: plan.identity.displayName)
          DetailRow(label: "Saved auth", value: plan.credentialDestination.path)
          if plan.mode == .full {
            DetailRow(label: "Shared Codex home", value: plan.sharedDestination.path)
            DetailRow(label: "Imported account data", value: plan.destination.path)
          }
          DetailRow(label: "Backup", value: plan.backup.path)
          DetailRow(
            label: "Space needed",
            value: ByteCountFormatter.string(
              fromByteCount: plan.requiredBytes, countStyle: .file))
        }
        if !plan.warnings.isEmpty {
          Section("Warnings") {
            WarningList(warnings: plan.warnings) { model.copyWarnings($0) }
          }
        }
        if !plan.conflicts.isEmpty {
          Section("Conflicts") {
            ForEach(plan.conflicts) { conflict in
              VStack(alignment: .leading, spacing: AIMTheme.rowSpacing) {
                AIMCopyablePath(path: conflict.relativePath)
                Text(
                  conflict.affectsAllAccounts
                    ? "This settings choice affects every account opened from this Mac."
                    : "The saved credential differs from this source."
                ).aimText(.secondary)
                HStack(spacing: AIMTheme.rowSpacing) {
                  AIMSegmentedPicker(options: [Optional(ConflictChoice.keepShared), .useImported], selection: Binding(
                    get: { model.conflictChoices[conflict.relativePath] },
                    set: { model.conflictChoices[conflict.relativePath] = $0 }
                  ), accessibilityLabel: "Choice", label: {
                    $0 == .useImported ? "Use imported" : (conflict.affectsAllAccounts ? "Keep shared" : "Keep saved")
                  })
                  .fixedSize()
                  if conflict.externalTarget != nil
                    && model.conflictChoices[conflict.relativePath] == .useImported
                    && conflict.externalTargetBytes == nil
                  {
                    AIMButton(title: "Review linked data", disabled: model.isBusy) {
                      Task { await model.reviewExternalSetting(conflict.relativePath) }
                    }
                  }
                }
              }
            }
          }
        }
        Section("Manifest · \(plan.manifest.filter(\.selected).count) selected") {
          ForEach(plan.manifest) { entry in
            HStack(spacing: AIMTheme.rowSpacing) {
              AIMIcon(name: entry.selected ? .check : .minimize).aimFont(.body)
                .foregroundStyle(entry.selected ? AIMTheme.green : Color.secondary)
              AIMCopyablePath(path: entry.relativePath)
              Spacer()
              Text(entry.disposition).aimText(.secondary)
            }
          }
        }
      }
      ImportFooter(step: 2) {
        AIMButton(title: "Back") { model.resetImport() }
      } trailing: {
        AIMButton(title: "Import account", tone: .primary, disabled: !complete || model.isBusy) {
          Task { await model.commitImport() }
        }
      }
      .padding(AIMTheme.pageMargin)
    }
  }
}
private struct ImportResultPage: View {
  let result: ImportResult
  @ObservedObject var model: AccountViewModel
  @State private var accountName = ""
  @State private var draftName = ""
  var body: some View {
    VStack(spacing: 0) {
      AIMSheetForm {
        Section(result.unresolved.isEmpty ? "Import complete" : "Review required") {
          HStack(spacing: AIMTheme.sectionSpacing) {
            AIMIcon(name: result.unresolved.isEmpty ? .check : .warning).aimFont(.section)
              .foregroundStyle(result.unresolved.isEmpty ? AIMTheme.green : AIMTheme.amber)
            VStack(alignment: .leading, spacing: 2) {
              Text(result.account.identity.accountLabel).aimText(.section)
              Text(EmailPrivacy.display(result.verification.detail)).aimText(.secondary)
            }
            Spacer()
          }
          TextField("Name", text: $accountName, prompt: Text("Automatic name"))
            .focusedOnAppear()
            .onSubmit(finish)
            .disabled(!model.canRename(result.account))
            .accessibilityHint("Name this account. Leave it as is to keep the automatic name.")
        }
        Section("Result") {
          DetailRow(label: "Saved auth", value: result.account.credentialFile.path)
          DetailRow(label: "Backup", value: result.backup.path)
          DetailRow(
            label: "Imported",
            value: "\(result.importedFiles) files and \(result.importedChats) chats")
        }
        if !result.unresolved.isEmpty {
          Section("Unresolved items") {
            WarningList(warnings: result.unresolved) { model.copyWarnings($0) }
          }
        }
        Section {
          Notice(
            text:
              "The imported account is ready. Choose Use for new Codex sessions when you want to switch.",
            tone: AIMTheme.blue, icon: .success)
        }
      }
      ImportFooter(step: 3) {
        AIMButton(title: "Refresh usage", icon: .refresh, disabled: model.isBusy) {
          Task { await model.refreshAnyUsage(accountID: result.account.id) }
        }
      } trailing: {
        AIMButton(title: "Done", tone: .primary, action: finish)
      }
      .padding(AIMTheme.pageMargin)
    }
    .onChange(of: result.account.id, initial: true) {
      draftName = result.account.identity.renameDraft
      accountName = draftName
    }
  }

  private func finish() {
    let (name, draft) = (accountName, draftName)
    Task { await model.finishAddedAccount(name: name, draft: draft) }
  }
}

extension AccountIdentity {
  fileprivate var heroName: String { accountLabel }
  fileprivate var displayName: String {
    if providerID == .droid || label != nil { return accountLabel }
    if let email, let workspaceID { return "\(EmailPrivacy.display(email)) · \(workspaceID)" }
    if EmailPrivacy.isPrivacyMode() { return accountLabel }
    return email.map { EmailPrivacy.display($0) } ?? accountID ?? "Unresolved account"
  }
}
extension VerificationState {
  var attentionLabel: String? {
    switch self {
    case .imported: "Check required"
    case .needsSignIn: "Needs sign-in"
    case .verifiedLocally, .verifiedWithCodex: nil
    case .unsupported: "Unsupported"
    }
  }
  var color: Color {
    switch self {
    case .verifiedLocally, .verifiedWithCodex: AIMTheme.green
    case .needsSignIn: AIMTheme.amber
    case .unsupported: AIMTheme.red
    case .imported: AIMTheme.blue
    }
  }
}
extension SourceSupport {
  fileprivate var label: String {
    switch self {
    case .supportedChatGPT: "ChatGPT account"
    case .supportedOAuth: "Subscription OAuth"
    case .apiKey: "API key"
    case .missingAuth: "Missing auth"
    case .malformedAuth: "Malformed auth"
    case .keychainOnly: "Keychain only"
    case .unknown: "Unknown format"
    }
  }
}
