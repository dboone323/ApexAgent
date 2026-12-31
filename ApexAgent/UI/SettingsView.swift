import SwiftUI
import Speech
import AppKit
import Foundation

struct VoicePermissionStatus: View {
    @State private var status: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    @State private var checked = false

    var body: some View {
        let statusLabel = Self.statusLabel(status: status, checked: checked)
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(statusLabel)
                .font(.system(size: 11))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("voicePermissionStatus")
        .accessibilityLabel(Self.accessibilityLabel(for: statusLabel))
        .task {
            status = SFSpeechRecognizer.authorizationStatus()
            checked = true
        }
    }

    private var color: Color {
        if !checked { return .secondary }
        switch status {
        case .authorized: return .green
        case .denied, .restricted: return .red
        default: return .yellow
        }
    }

    static func accessibilityLabel(for statusLabel: String) -> String {
        "Speech recognition permission: \(statusLabel)"
    }

    static func statusLabel(status: SFSpeechRecognizerAuthorizationStatus, checked: Bool) -> String {
        if !checked { return "checking..." }
        switch status {
        case .authorized: return "granted"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not set"
        @unknown default: return "unknown"
        }
    }
}

private struct WorkspaceSkillApprovalView: View {
    let workspacePath: String
    @State private var candidates: [WorkspaceSkillApproval] = []
    @State private var selected: WorkspaceSkillApproval?

    var body: some View {
        Text("Approve only skill instructions you trust. Changes to the instructions or manifest require review again.")
            .font(.caption)
            .foregroundStyle(.secondary)
        Button("Review skills in this workspace") {
            candidates = SkillCatalog.workspaceSkillsForReview(workspacePath: workspacePath)
        }
        ForEach(candidates) { skill in
            HStack {
                Text(verbatim: skill.manifest.name)
                Spacer()
                if skill.isApproved {
                    Button("Revoke") {
                        skill.setApproved(false)
                        candidates = SkillCatalog.workspaceSkillsForReview(workspacePath: workspacePath)
                    }
                } else {
                    Button("Review…") { selected = skill }
                }
            }
        }
        .onChange(of: workspacePath) {
            selected = nil
            candidates = []
        }
        .sheet(item: $selected) { skill in
            VStack(alignment: .leading, spacing: 12) {
                Text("Review workspace instructions").font(.headline)
                Text(verbatim: skill.source).font(.caption).textSelection(.enabled)
                Text(verbatim: skill.manifest.description).font(.caption)
                Text("Triggers: \(skill.manifest.triggerTerms.joined(separator: ", "))").font(.caption)
                ScrollView {
                    Text(verbatim: skill.instructions)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { selected = nil }.keyboardShortcut(.cancelAction)
                    Button("Approve this version") {
                        // Refuse to approve what changed while the review sheet was open.
                        if SkillCatalog.workspaceSkillsForReview(workspacePath: workspacePath)
                            .contains(where: { $0.id == skill.id }) {
                            skill.setApproved(true)
                        }
                        candidates = SkillCatalog.workspaceSkillsForReview(workspacePath: workspacePath)
                        selected = nil
                    }
                }
            }
            .padding(20)
            .frame(width: 540, height: 360)
        }
    }
}

/// Local owner controls for the built-in tool lifecycle rules.
private struct ToolCompletionHookSettings: View {
    private let hook = ToolCompletionReceiptHook.shared
    private let entryHook = ToolEntryReceiptHook.shared
    private let fileEditHook = ToolCompletionReceiptHook.fileEdits

    var body: some View {
        let rule = hook.snapshot
        let entry = entryHook.snapshot
        let edits = fileEditHook.snapshot
        Form {
            Section("Before tool execution") {
                Button(entry.enabled ? "Stop recording starts" : "Record tool starts") {
                    entryHook.setEnabled(!entry.enabled)
                }
                .accessibilityIdentifier("lifecycleHookEntryToggle")
                Text(entry.enabled ? "On" : "Off")
                    .accessibilityIdentifier("lifecycleHookEntryMode")
                LabeledContent("Tool starts this session", value: String(entry.count))
                Text("Count only calls that reach the tool body. No input is recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("After tool execution") {
                Text("Record only the outcome of tools that actually run. This local rule never executes commands or stores inputs or results.")
                Text(rule.rule.rawValue).accessibilityIdentifier("lifecycleHookMode")
                Button("Record failures only") { hook.select(.failures) }
                    .accessibilityIdentifier("lifecycleHookFailures")
                    .disabled(rule.rule == .failures)
                Button("Record all completions") { hook.select(.all) }
                    .accessibilityIdentifier("lifecycleHookAll")
                    .disabled(rule.rule == .all)
                Button("Turn off") { hook.select(.off) }
                    .accessibilityIdentifier("lifecycleHookOff")
                    .disabled(rule.rule == .off)
            }
            Section("After local file edits") {
                let enabled = edits.rule == .all
                Button(enabled ? "Stop recording file edits" : "Record local file edits") {
                    fileEditHook.select(enabled ? .off : .all)
                }
                .accessibilityIdentifier("lifecycleHookFileEditToggle")
                Text(enabled ? "On" : "Off")
                    .accessibilityIdentifier("lifecycleHookFileEditMode")
                LabeledContent("Verified local file edits this session", value: String(edits.count))
                    .accessibilityIdentifier("lifecycleHookFileEditCount")
                Text("Counts verified atomic writes and patches from local file tools. No paths or file contents are recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Current session") {
                LabeledContent("Matching executions", value: String(rule.count))
                    .accessibilityIdentifier("lifecycleHookCount")
                LabeledContent("Most recent outcome", value: rule.last?.rawValue.capitalized ?? "None")
                Text("Changing modes clears these receipts. Hooks are off after relaunch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Lifecycle Hooks")
    }
}

private struct ShortcutsInventorySettings: View {
    @State private var running = false
    @State private var checked = false
    @State private var count: Int?

    var body: some View {
        Form {
            Section("Read-only connection check") {
                Text("Ask macOS how many shortcuts are available. This does not run or change any shortcuts and does not show their names here.")
                Button("Check Apple Shortcuts") {
                    guard !running else { return }
                    running = true
                    count = nil
                    Task {
                        if let snapshot = try? await AppleShortcutInventory.load() {
                            count = snapshot.count
                        }
                        checked = true
                        running = false
                    }
                }
                .disabled(running)
                .accessibilityIdentifier("checkShortcutsInventory")
                Text(statusText).accessibilityIdentifier("shortcutsInventoryStatus")
                if let count {
                    LabeledContent("Available shortcuts", value: String(count))
                        .accessibilityIdentifier("shortcutsInventoryCount")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Apple Shortcuts")
    }

    private var statusText: String {
        if running { return "Checking Apple Shortcuts…" }
        if !checked { return "Not checked" }
        return count == nil ? "Apple Shortcuts unavailable" : "Apple Shortcuts connection verified"
    }
}

enum IsolationMode: String, CaseIterable, Identifiable {
    case none = "None"
    case appleContainer = "Apple Container"
    case docker = "Docker"
    
    var id: String { self.rawValue }
}

private struct LocalMCPServerSettings: View {
    @State private var running = false
    @State private var status = "Not checked"

    var body: some View {
        Form {
            Section("Public capabilities only") {
                Text("A local MCP client can launch ApexAgent over standard input and output. This exposes only the public capability card, not Spaces, tasks, chats, files, or tools.")
                if let path = Bundle.main.executableURL?.path {
                    LabeledContent("Executable", value: path).textSelection(.enabled)
                    LabeledContent("Argument", value: LocalMCPStdioServer.launchArgument).textSelection(.enabled)
                    Button("Check Local Connection") {
                        guard !running, let executable = Bundle.main.executableURL else { return }
                        running = true
                        status = "Checking local connection…"
                        Task {
                            let verified = await LocalMCPStdioServer.verifyConnection(executable: executable)
                            status = verified ? "Local MCP connection verified" : "Local MCP connection failed"
                            running = false
                        }
                    }
                    .disabled(running)
                    .accessibilityIdentifier("checkLocalMCPConnection")
                }
                Text(status).accessibilityIdentifier("localMCPConnectionStatus")
                Text("The check launches and closes one local process. It never opens a network port.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Local MCP Server")
    }
}

struct SettingsView: View {
    @Environment(AgentOrchestrator.self) private var orchestrator
    @Environment(\.dismiss) private var dismiss
    @State private var braveAPIKey: String = ""
    @State private var tavilyAPIKey: String = ""
    @State private var geminiAPIKey: String = ""
    @State private var geminiSaveStatus = ""
    @State private var geminiModel: String = "gemini-3.8-flash"
    @State private var copilotModel: String = "gpt-4o"
    @State private var copilotToken: String = ""
    @State private var autoTieringStrategy: AutoTieringStrategy = .balanced
    @State private var ollamaHostURL: String = "http://localhost:11434"
    @State private var ollamaModel: String = "gemma4:12b"
    @State private var localInstructions: String = ""
    @State private var publicReaderOrigins = ""
    @State private var publicReaderOriginsStatus = ""
    @State private var showingResetConfirm = false
    @State private var showingLocalSchedule = false
    @State private var showingLocalRunHistory = false
    @State private var showingQuickModeConfirm = false
    @State private var pendingQuickModeAction: (() -> Void)?
    @State private var braveSaveTask: Task<Void, Never>?
    @State private var tavilySaveTask: Task<Void, Never>?
    @State private var geminiSaveTask: Task<Void, Never>?
    @State private var ollamaURLSaveTask: Task<Void, Never>?
    @State private var sandboxStateDescription: String = "Stopped"
    @State private var isSandboxRunning: Bool = false
    @State private var isSandboxTransitioning: Bool = false
    @State private var sandboxPollTask: Task<Void, Never>?
    @ObservedObject private var accountManager = UserAccountManager.shared
    @ObservedObject private var workspaceManager = WorkspaceSecurityManager.shared

    private var isolationMode: Binding<IsolationMode> {
        Binding(
            get: {
                if appleContainersEnabled { return .appleContainer }
                if dockerSandboxingEnabled { return .docker }
                return .none
            },
            set: { newValue in
                switch newValue {
                case .none:
                    appleContainersEnabled = false
                    dockerSandboxingEnabled = false
                case .appleContainer:
                    appleContainersEnabled = true
                    dockerSandboxingEnabled = false
                case .docker:
                    appleContainersEnabled = false
                    dockerSandboxingEnabled = true
                }
            }
        )
    }
    @AppStorage("apex.requireConfirmationAll") private var requireConfirmAll: Bool = false
    @AppStorage("apex.voiceModeEnabled") private var voiceModeEnabled: Bool = false
    @AppStorage("apex.appleContainersEnabled") private var appleContainersEnabled: Bool = false
    @AppStorage("apex.appleContainerImage") private var appleContainerImage: String = "swift:latest"
    @AppStorage("apex.containerCPUs") private var containerCPUs: Int = 4
    @AppStorage("apex.containerMemoryMB") private var containerMemoryMB: Int = 1024
    @AppStorage("apex.dockerSandboxingEnabled") private var dockerSandboxingEnabled: Bool = false
    @AppStorage("apex.dockerImage") private var dockerImage: String = "swift:latest"
    @AppStorage("apex.collaborativeServerEnabled") private var collaborativeServerEnabled: Bool = false
    @AppStorage("apex.collaborativeServerPort") private var collaborativeServerPort: Int = 1340
    @AppStorage("apex.lanModeEnabled") private var lanModeEnabled: Bool = false
    @State private var collabToken: String = ""
    @AppStorage("apex.multiAgentModeEnabled") private var multiAgentModeEnabled: Bool = false
    @AppStorage("apex.voiceLocale") private var voiceLocale: String = "en-US"
    @AppStorage("apex.voiceSpeechRate") private var voiceSpeechRate: Double = 0.52
    @AppStorage("apex.reasoningBudget") private var reasoningBudget: String = "moderate"
    @AppStorage("apex.maxResponseTokens") private var maxResponseTokens: Int = 4096
    @AppStorage("apex.autoApproveToolCalls") private var autoApproveToolCalls: Bool = false
    @AppStorage(KeychainOptIn.defaultsKey) private var keychainOptIn: Bool = false
    @State private var isDaemonInstalled: Bool = false
    @State private var proactiveScheduler = ProactiveScheduler.shared
    @State private var alwaysAllowKeys: [String] = []
    @State private var isLoaded: Bool = false
    @State private var showingAgentGovernanceDashboard: Bool = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    accountAndWorkspaceSection
                    Section("Integrations") {
                        NavigationLink {
                            PluginsHubView()
                        } label: {
                            Label("Plugins", systemImage: "puzzlepiece.extension")
                        }
                        .accessibilityIdentifier("openPluginsHub")
                        NavigationLink {
                            ShortcutsInventorySettings()
                        } label: {
                            Label("Apple Shortcuts", systemImage: "square.on.square")
                        }
                        .accessibilityIdentifier("openShortcutsInventory")
                    }
                    Section("Automation") {
                        NavigationLink {
                            ToolCompletionHookSettings()
                        } label: {
                            Label("Lifecycle Hooks", systemImage: "arrow.triangle.branch")
                        }
                        .accessibilityIdentifier("openLifecycleHooks")
                    }
                    Section("Local server") {
                        NavigationLink {
                            LocalMCPServerSettings()
                        } label: {
                            Label("Local MCP Server", systemImage: "terminal")
                        }
                        .accessibilityIdentifier("openLocalMCPServer")
                    }
                    Section("Scheduled work") {
                        Button("Schedule Local Note") { showingLocalSchedule = true }
                            .accessibilityIdentifier("openScheduledLocalNote")
                        Button("Local Run History") { showingLocalRunHistory = true }
                            .accessibilityIdentifier("openScheduledLocalRunHistory")
                    }
                    modelConfigSection
                    reasoningSection
                    apiCredentialsSection
                    tieringStrategySection
                    ollamaSection
                    safetySection
                    publicWebReaderSection
                    voiceSection
                    containersSection
                    permissionsSection
                    collaborativeSection
                    TelegramIdentitySettingsSection()
                    a2aSection
                    cognitiveMemorySection
                    enterpriseSecuritySection
                    skillSettingsSections
                    routinesSection
                    daemonSection
                    proactivitySection
                    toolGovernanceSection
                    instructionsSection
                    quickModesSection
                    conversationDataSection
                }
                .formStyle(.grouped)
                .onAppear {
                    if DeepLinkNavigationState.shared.selectedRoutineId != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            withAnimation {
                                proxy.scrollTo("routinesSection", anchor: .top)
                            }
                        }
                    } else if DeepLinkNavigationState.shared.selectedSkillName != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            withAnimation {
                                proxy.scrollTo("skillsSection", anchor: .top)
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showingLocalSchedule) { ScheduledLocalNoteSettings() }
            .sheet(isPresented: $showingLocalRunHistory) { RoutineRunHistorySheet() }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settingsDoneButton")
                }
            }
            .onAppear {
                braveAPIKey = keychainOptIn ? (KeychainManager.get(key: "braveSearchAPIKey") ?? "") : ""
                tavilyAPIKey = keychainOptIn ? (KeychainManager.get(key: "tavilyAPIKey") ?? "") : ""
                geminiAPIKey = keychainOptIn ? ModelRegistry.geminiAPIKey() : ""
                 autoTieringStrategy = ModelRegistry.activeTieringStrategy()
                 geminiModel = ModelRegistry.geminiModel()
                 copilotModel = ModelRegistry.copilotModel()
                 copilotToken = ModelRegistry.copilotToken()
                 ollamaHostURL = UserDefaults.standard.string(forKey: "apex.ollamaHostURL") ?? "http://localhost:11434"
                 ollamaModel = UserDefaults.standard.string(forKey: "apex.ollamaModel") ?? "gemma4:12b"
                 localInstructions = orchestrator.agentInstructions
                 publicReaderOrigins = WebReaderDestinationPreferences.editingText(for: WebReaderDestinationPreferences.entries)
                 orchestrator.multiAgentModeEnabled = multiAgentModeEnabled
                 startSandboxStatusPolling()
                 refreshDaemonStatus()
                 refreshAlwaysAllowKeys()
                 isLoaded = true
            }
            .onDisappear {
                 sandboxPollTask?.cancel()
            }
            .frame(minWidth: 480, minHeight: 520)
            .accessibilityIdentifier("settingsForm")
            .confirmationDialog("Change Agent Mode?", isPresented: $showingQuickModeConfirm, titleVisibility: .visible) {
                Button("Change Mode", role: .destructive) {
                    pendingQuickModeAction?()
                }
            } message: {
                Text("This will overwrite the current system prompt instructions and reset the model session.")
            }
        }
    }

    // MARK: - Subsections

    @ViewBuilder
    private var accountAndWorkspaceSection: some View {
        Section("Account & Workspace") {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(accountManager.displayName)
                            .font(.system(size: 13, weight: .semibold))
                        if let email = accountManager.email {
                            Text(email)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(accountManager.accountType == .apple ? "Apple Account" : "Local Guest Profile")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: accountManager.accountType == .apple ? "apple.logo" : "person.crop.circle")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.accentColor)
                }

                Spacer()

                if accountManager.isAuthenticated && accountManager.accountType == .apple {
                    Button("Sign Out") {
                        accountManager.signOut()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Toggle("Sync Settings Across Instances (iCloud)", isOn: $accountManager.syncSettingsAcrossInstances)
                .font(.system(size: 12))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active Working Directory")
                            .font(.system(size: 12, weight: .medium))
                        Text(workspaceManager.activeWorkspacePath ?? "No directory selected")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    Button(workspaceManager.hasWorkspaceConfigured ? "Change…" : "Select Folder…") {
                        _ = workspaceManager.promptUserForWorkspace()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text("Folder permissions are saved as security-scoped bookmarks and never re-prompt on launch.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var modelConfigSection: some View {
        Section("Model Configuration") {
            @Bindable var orch = orchestrator

            Picker("Model Provider", selection: $orch.modelPreference) {
                ForEach(AgentModelPreference.allCases) { preference in
                    Text(preference.rawValue).tag(preference)
                }
            }
            .pickerStyle(.menu)
            .onChange(of: orchestrator.modelPreference) {
                orchestrator.resetSession()
            }

            HStack {
                Label("Availability Status", systemImage: "cpu")
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                Spacer()
                ModelStatusBadge()
            }

            HStack {
                Label(modelPrivacyText, systemImage: modelPrivacyIcon)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
                Spacer()
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AppTheme.Palette.success)
            }
            .font(AppTheme.Font.body(12))
        }
    }

    @ViewBuilder
    private var reasoningSection: some View {
        Section("Reasoning & Output") {
            Picker("Reasoning Budget", selection: $reasoningBudget) {
                Text("Off").tag("off")
                Text("Light").tag("light")
                Text("Moderate").tag("moderate")
                Text("Deep").tag("deep")
            }
            .pickerStyle(.menu)
            .help("Controls on-device/PCC reasoning effort via the native DynamicProfile .reasoningLevel modifier.")

            Stepper("Max Response Tokens: \(maxResponseTokens)", value: $maxResponseTokens, in: 256...32768, step: 256)
                .help("Caps generated tokens via the native DynamicProfile .maximumResponseTokens modifier.")
        }
    }

    @ViewBuilder
    private var apiCredentialsSection: some View {
        Section("API Credentials (Keychain)") {
            Toggle("Use macOS Keychain", isOn: $keychainOptIn)
                .help("Off by default. When off, ApexAgent never reads or writes Keychain items and shows no system prompts. Turning this off does not delete saved credentials, and turning it on does not restore them.")
            if !keychainOptIn {
                Text("Keychain access is off. Enable it to enter or save API keys. Saved credentials are not deleted.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
            SecureField("Brave Search API Key", text: $braveAPIKey)
                .disabled(!keychainOptIn)
                .font(AppTheme.Font.mono(13))
                .accessibilityLabel("Brave Search API Key")
                .onChange(of: braveAPIKey) {
                    guard isLoaded else { return }
                    braveSaveTask?.cancel()
                    braveSaveTask = Task {
                        try? await Task.sleep(for: .seconds(0.5))
                        guard !Task.isCancelled else { return }
                        KeychainManager.save(key: "braveSearchAPIKey", value: braveAPIKey)
                    }
                }
                .onSubmit {
                    braveSaveTask?.cancel()
                    KeychainManager.save(key: "braveSearchAPIKey", value: braveAPIKey)
                }

            SecureField("Tavily Search API Key", text: $tavilyAPIKey)
                .disabled(!keychainOptIn)
                .font(AppTheme.Font.mono(13))
                .accessibilityLabel("Tavily Search API Key")
                .onChange(of: tavilyAPIKey) {
                    guard isLoaded else { return }
                    tavilySaveTask?.cancel()
                    tavilySaveTask = Task {
                        try? await Task.sleep(for: .seconds(0.5))
                        guard !Task.isCancelled else { return }
                        KeychainManager.save(key: "tavilyAPIKey", value: tavilyAPIKey)
                    }
                }
                .onSubmit {
                    tavilySaveTask?.cancel()
                    KeychainManager.save(key: "tavilyAPIKey", value: tavilyAPIKey)
                }

            SecureField("Gemini API Key", text: $geminiAPIKey)
                .disabled(!keychainOptIn)
                .font(AppTheme.Font.mono(13))
                .accessibilityLabel("Gemini API Key")
                .onChange(of: geminiAPIKey) {
                    guard isLoaded else { return }
                    geminiSaveTask?.cancel()
                    geminiSaveTask = Task {
                        try? await Task.sleep(for: .seconds(0.5))
                        guard !Task.isCancelled else { return }
                        geminiSaveStatus = ModelRegistry.saveGeminiAPIKey(geminiAPIKey)
                            ? "Gemini API key saved to Keychain."
                            : "Gemini API key could not be saved to Keychain."
                    }
                }
                .onSubmit {
                    geminiSaveTask?.cancel()
                    geminiSaveStatus = ModelRegistry.saveGeminiAPIKey(geminiAPIKey)
                        ? "Gemini API key saved to Keychain."
                        : "Gemini API key could not be saved to Keychain."
                }
            if !geminiSaveStatus.isEmpty {
                Text(geminiSaveStatus)
                    .font(.caption)
                    .foregroundStyle(geminiSaveStatus.contains("could not") ? .red : .secondary)
                    .accessibilityIdentifier("geminiKeySaveStatus")
            }

            Picker("Gemini Model", selection: $geminiModel) {
                ForEach(ModelRegistry.supportedGeminiModels, id: \.self) { model in
                    Text(model).tag(model)
                }
            }
            .onChange(of: geminiModel) {
                ModelRegistry.setGeminiModel(geminiModel)
            }

            HStack(spacing: AppTheme.Spacing.sm) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                Text("API keys are stored in the macOS Keychain. Supports gemini-3.8-flash and gemini-3.1-pro.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }

        Section("🐙 GitHub Copilot") {
            Picker("Copilot Model", selection: $copilotModel) {
                ForEach(ModelRegistry.supportedCopilotModels, id: \.self) { model in
                    Text(model).tag(model)
                }
            }
            .onChange(of: copilotModel) {
                ModelRegistry.setCopilotModel(copilotModel)
            }

            SecureField("GitHub Token (optional override)", text: $copilotToken)
                .font(AppTheme.Font.mono(13))
                .onChange(of: copilotToken) {
                    ModelRegistry.setCopilotToken(copilotToken)
                }

            HStack(spacing: AppTheme.Spacing.sm) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
                Text("Automatically detects active gh CLI login or GitHub Keychain credentials.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }
    }

    @ViewBuilder
    private var tieringStrategySection: some View {
        Section("Auto Model Tiering & Balance") {
            Picker("Routing Strategy", selection: $autoTieringStrategy) {
                ForEach(AutoTieringStrategy.allCases) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
            .accessibilityLabel("Routing Strategy")
            .onChange(of: autoTieringStrategy) {
                UserDefaults.standard.set(autoTieringStrategy.rawValue, forKey: ModelRegistry.tieringStrategyKey)
            }

            Text(tieringStrategyDescription)
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)
        }
    }

    @ViewBuilder
    private var ollamaSection: some View {
        Section("Ollama Settings") {
            TextField("Ollama Host URL", text: $ollamaHostURL)
                .font(AppTheme.Font.mono(13))
                .autocorrectionDisabled()
                .accessibilityLabel("Ollama Host URL")
                .onChange(of: ollamaHostURL) {
                    ollamaURLSaveTask?.cancel()
                    ollamaURLSaveTask = Task {
                        try? await Task.sleep(for: .seconds(0.5))
                        guard !Task.isCancelled else { return }
                        UserDefaults.standard.set(ollamaHostURL, forKey: "apex.ollamaHostURL")
                    }
                }
                .onSubmit {
                    ollamaURLSaveTask?.cancel()
                    UserDefaults.standard.set(ollamaHostURL, forKey: "apex.ollamaHostURL")
                }

            TextField("Ollama Model Name", text: $ollamaModel)
                .font(AppTheme.Font.mono(13))
                .autocorrectionDisabled()
                .accessibilityLabel("Ollama Model Name")
                .onChange(of: ollamaModel) {
                    UserDefaults.standard.set(ollamaModel, forKey: "apex.ollamaModel")
                }
        }
    }

    @ViewBuilder
    private var publicWebReaderSection: some View {
        Section("Public Web Reader") {
            TextField("Allowed origins, one per line", text: $publicReaderOrigins, axis: .vertical)
                .lineLimit(2...5)
                .autocorrectionDisabled()
            Text("Enter exact HTTP(S) origins, such as https://swift.org. No paths or sign-ins. An empty list blocks all requests.")
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)
            Button("Save Allowed Origins") {
                if WebReaderDestinationPreferences.save(lines: publicReaderOrigins) {
                    publicReaderOrigins = WebReaderDestinationPreferences.editingText(for: WebReaderDestinationPreferences.entries)
                    publicReaderOriginsStatus = "Saved for new reader requests."
                } else {
                    publicReaderOriginsStatus = "Not saved. Each line must be an HTTP(S) origin without credentials, a path, a query, or a fragment."
                }
            }
            if !publicReaderOriginsStatus.isEmpty {
                Text(publicReaderOriginsStatus)
                    .font(AppTheme.Font.caption(11))
            }
        }
    }

    @ViewBuilder
    private var safetySection: some View {
        Section("Safety & Orchestration") {
            Toggle(isOn: $requireConfirmAll) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Confirm all tool calls")
                    Text("Ask for approval before every tool execution (not just destructive ones)")
                        .font(AppTheme.Font.caption(11))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }
            .onChange(of: requireConfirmAll) {
                orchestrator.requireConfirmationForAll = requireConfirmAll
            }

            Toggle(isOn: $multiAgentModeEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Multi-Agent Collaboration")
                    Text("Apex Prime coordinates specialized Codex, Nexus, Pilot, Oracle, Auditor, Aura, and Chronos agents")
                        .font(AppTheme.Font.caption(11))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }
            .onChange(of: multiAgentModeEnabled) {
                orchestrator.multiAgentModeEnabled = multiAgentModeEnabled
                orchestrator.resetSession()
            }
        }
    }

    @ViewBuilder
    private var voiceSection: some View {
        Section("Voice Settings") {
            Toggle(isOn: $voiceModeEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Speak responses (Voice Mode)")
                    Text("Automatically speak the assistant's responses using system text-to-speech")
                        .font(AppTheme.Font.caption(11))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }

            if voiceModeEnabled {
                Picker("Voice Language", selection: $voiceLocale) {
                    Text("English (US)").tag("en-US")
                    Text("English (UK)").tag("en-GB")
                    Text("Spanish (Spain)").tag("es-ES")
                    Text("French (France)").tag("fr-FR")
                    Text("German (Germany)").tag("de-DE")
                    Text("Japanese (Japan)").tag("ja-JP")
                    Text("Chinese (China)").tag("zh-CN")
                }
                .pickerStyle(.menu)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Speech Rate")
                        Spacer()
                        Text(String(format: "%.2f", voiceSpeechRate))
                            .font(AppTheme.Font.mono(11))
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    Slider(value: $voiceSpeechRate, in: 0.1...1.0, step: 0.05)
                }

                HStack {
                    Label("Voice Permissions", systemImage: "mic.fill")
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                    Spacer()
                    VoicePermissionStatus()
                        .font(AppTheme.Font.caption(11))
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var containersSection: some View {
        Section("Sandboxing & Isolation") {
            Picker("Sandbox Mode", selection: isolationMode) {
                ForEach(IsolationMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if appleContainersEnabled {
                TextField("Apple Container Image", text: $appleContainerImage)
                    .font(AppTheme.Font.mono(13))
                    .autocorrectionDisabled()
                    .accessibilityLabel("Apple Container Image")
                
                Stepper("CPUs: \(containerCPUs)", value: $containerCPUs, in: 1...8)
                
                Stepper("Memory: \(containerMemoryMB) MB", value: $containerMemoryMB, in: 512...8192, step: 256)
                
                HStack {
                    Text("Sandbox: \(sandboxStateDescription)")
                        .font(AppTheme.Font.caption(11))
                        .foregroundColor(.secondary)
                    Spacer()
                    if isSandboxTransitioning {
                        ProgressView()
                            .controlSize(.small)
                    } else if isSandboxRunning {
                        Button("Stop Sandbox") {
                            Task {
                                if let manager = ContainerBridge.shared {
                                    try? await manager.stopContainer()
                                    startSandboxStatusPolling()
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    } else {
                        Button("Start Sandbox") {
                            Task {
                                if let manager = ContainerBridge.shared {
                                    try? await manager.startContainer()
                                    startSandboxStatusPolling()
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
                    }
                }
                .padding(.top, 4)
            }

            if dockerSandboxingEnabled {
                TextField("Docker Image", text: $dockerImage)
                    .font(AppTheme.Font.mono(13))
                    .autocorrectionDisabled()
                    .accessibilityLabel("Docker Image")
            }
        }
    }

    @ViewBuilder
    private var permissionsSection: some View {
        Section {
            if let perms = orchestrator.permissions {
                VStack(alignment: .leading, spacing: 10) {
                    Text("System Access Checks")
                        .font(AppTheme.Font.headline(11, weight: .bold))
                        .foregroundStyle(AppTheme.Palette.textSecondary)

                    Toggle(isOn: Binding(
                        get: { perms.accessibilityAllowed },
                        set: { perms.accessibilityAllowed = $0; try? orchestrator.modelContext?.save() }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Accessibility Entitlement Check")
                            Text("Check and run GUI accessibility control tools.")
                                .font(AppTheme.Font.caption(11))
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { perms.screenRecordingAllowed },
                        set: { perms.screenRecordingAllowed = $0; try? orchestrator.modelContext?.save() }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Screen Recording Entitlement Check")
                            Text("Check and allow screen capture capabilities.")
                                .font(AppTheme.Font.caption(11))
                        }
                    }

                    Toggle(isOn: Binding(
                        get: { perms.systemAudioRecordingAllowed },
                        set: { perms.systemAudioRecordingAllowed = $0; try? orchestrator.modelContext?.save() }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("System Audio Recording")
                            Text("Allow capturing microphone and system audio.")
                                .font(AppTheme.Font.caption(11))
                                .foregroundStyle(AppTheme.Palette.textSecondary)
                        }
                    }
                }
                .padding(.vertical, AppTheme.Spacing.xs)

                VStack(alignment: .leading, spacing: 10) {
                    Text("User Folders Access")
                        .font(AppTheme.Font.headline(11, weight: .bold))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .padding(.top, 4)

                    Text("If any folder access is disabled, launched subprocesses will be sandboxed to prevent repeated OS TCC prompts.")
                        .font(AppTheme.Font.caption(11))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .padding(.bottom, 4)

                    Toggle("Music Folder (~/Music)", isOn: Binding(
                        get: { perms.musicFolderAllowed },
                        set: { perms.musicFolderAllowed = $0; try? orchestrator.modelContext?.save() }
                    ))

                    Toggle("Desktop Folder (~/Desktop)", isOn: Binding(
                        get: { perms.desktopFolderAllowed },
                        set: { perms.desktopFolderAllowed = $0; try? orchestrator.modelContext?.save() }
                    ))

                    Toggle("Documents Folder (~/Documents)", isOn: Binding(
                        get: { perms.documentsFolderAllowed },
                        set: { perms.documentsFolderAllowed = $0; try? orchestrator.modelContext?.save() }
                    ))

                    Toggle("Downloads Folder (~/Downloads)", isOn: Binding(
                        get: { perms.downloadsFolderAllowed },
                        set: { perms.downloadsFolderAllowed = $0; try? orchestrator.modelContext?.save() }
                    ))
                }
                .padding(.vertical, AppTheme.Spacing.xs)
            } else {
                Text("Loading permissions...")
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        } header: {
            Text("Permissions & Sandboxing")
        }
    }

    @ViewBuilder
    private var collaborativeSection: some View {
        Section("Team Collaboration Server") {
            CollaborativeServerSettingsSection()
        }
    }

    @ViewBuilder
    private var a2aSection: some View {
        Section("A2A Interoperability") {
            A2ASettingsSection()
        }
    }

    @ViewBuilder
    private var cognitiveMemorySection: some View {
        Section("Cognitive Memory & Knowledge Graph") {
            CognitiveMemorySettingsSection()
        }
    }

    @ViewBuilder
    private var enterpriseSecuritySection: some View {
        Section("Enterprise Security & Virtualization") {
            EnterpriseSecuritySettingsSection()
        }
    }

    @ViewBuilder
    private var skillSettingsSections: some View {
        SkillsSection()
            .id("skillsSection")

        Section("Workspace skill approvals") {
            WorkspaceSkillApprovalView(workspacePath: orchestrator.currentWorkspacePath)
        }
    }

    @ViewBuilder
    private var routinesSection: some View {
        RoutinesSection()
            .id("routinesSection")
    }

    @ViewBuilder
    private var daemonSection: some View {
        Section("24/7 Background Daemon & Webhooks") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Supervised LaunchAgent Daemon")
                            .font(AppTheme.Font.headline(13, weight: .semibold))
                        Text(isDaemonInstalled ? "Daemon is installed & supervised by launchd." : "Daemon is not installed.")
                            .font(AppTheme.Font.caption(11))
                            .foregroundStyle(AppTheme.Palette.textSecondary)
                    }
                    Spacer()
                    Button(isDaemonInstalled ? "Uninstall Daemon" : "Install Daemon") {
                        toggleDaemon()
                    }
                    .buttonStyle(.bordered)
                    .tint(isDaemonInstalled ? .red : .green)
                }
                
                Divider()
                
                VStack(alignment: .leading, spacing: 4) {
                    Text("Webhook Ingress Endpoint")
                        .font(AppTheme.Font.headline(12, weight: .semibold))
                    Text("http://localhost:8800/hooks/<endpointId>")
                        .font(AppTheme.Font.mono(11))
                        .foregroundStyle(AppTheme.Palette.accent)
                    Text("Authorization: Bearer <secret> or header x-apex-secret: <secret>")
                        .font(AppTheme.Font.caption(10))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }
            .padding(.vertical, AppTheme.Spacing.xs)
        }
    }

    @ViewBuilder
    private var proactivitySection: some View {
        Section("Autonomous Bot Proactivity") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Autonomous Handoff & Confirmation Monitoring", isOn: $proactiveScheduler.isEnabled)
                    .font(AppTheme.Font.headline(13, weight: .semibold))

                Text("Proactively monitors stalled bot handoffs, unresolved approval gates, and routine execution errors to nudge teammates and prevent blocked workflows.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)

                if proactiveScheduler.isEnabled {
                    HStack {
                        Text("Active Proactive Findings: \(proactiveScheduler.activeFindings.count)")
                            .font(AppTheme.Font.caption(11))
                            .foregroundStyle(proactiveScheduler.activeFindings.isEmpty ? AppTheme.Palette.textSecondary : Color.orange)
                        Spacer()
                        Button("Run Scan Now") {
                            Task { await proactiveScheduler.evaluateNow() }
                        }
                        .font(AppTheme.Font.caption(11))
                    }
                }
            }
            .padding(.vertical, AppTheme.Spacing.xs)
        }
    }

    @ViewBuilder
    private var toolGovernanceSection: some View {
        Section("Tool Governance & Auto-Approval") {
            Toggle("Auto-Approve Safe Tool Calls", isOn: $autoApproveToolCalls)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Global Tool Access (Kill Switches)")
                    .font(AppTheme.Font.headline(12, weight: .semibold))
                Text("Disable high-risk tools app-wide across all agents and automated routines.")
                    .font(AppTheme.Font.caption(10))
                    .foregroundStyle(AppTheme.Palette.textSecondary)

                ForEach(["run_shell_command", "write_file", "delete_file", "run_applescript", "control_browser", "computer_use", "create_skill"], id: \.self) { toolName in
                    HStack {
                        Text(toolName)
                            .font(AppTheme.Font.mono(11))
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { ToolPolicy.shared.isGloballyAllowed(toolName) },
                            set: { allowed in
                                ToolPolicy.shared.setToolEnabled(toolName, enabled: allowed)
                            }
                        ))
                        .toggleStyle(.switch)
                    }
                }
            }
            .padding(.vertical, AppTheme.Spacing.xs)
            
            if !alwaysAllowKeys.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Remembered 'Always Allow' Grants")
                        .font(AppTheme.Font.headline(12, weight: .semibold))
                    ForEach(alwaysAllowKeys, id: \.self) { key in
                        HStack {
                            Text(key)
                                .font(AppTheme.Font.mono(11))
                            Spacer()
                            Button("Revoke") {
                                revokeKey(key)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.red)
                        }
                    }
                }
                .padding(.vertical, AppTheme.Spacing.xs)
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Agent Governance Dashboard")
                        .font(AppTheme.Font.headline(12, weight: .semibold))
                    Text("Spend limits, work completion value, and agent block/approve controls.")
                        .font(AppTheme.Font.caption(10))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
                Spacer()
                Button("Open Dashboard") {
                    showingAgentGovernanceDashboard = true
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, AppTheme.Spacing.xs)
            .sheet(isPresented: $showingAgentGovernanceDashboard) {
                AgentGovernanceView()
            }
        }
    }

    @ViewBuilder
    private var instructionsSection: some View {
        Section {
            TextEditor(text: $localInstructions)
                .font(AppTheme.Font.mono(12))
                .frame(minHeight: 180)

            HStack(spacing: AppTheme.Spacing.md) {
                Button("Reset to Default") {
                    localInstructions = AgentSystemPrompt.default
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Apply") {
                    orchestrator.updateInstructions(localInstructions)
                }
                .buttonStyle(.borderedProminent)
            }
        } header: {
            Text("Agent Instructions (System Prompt)")
        } footer: {
            Text("Changes take effect on the next new conversation.")
                .foregroundStyle(AppTheme.Palette.textSecondary)
        }
    }

    @ViewBuilder
    private var quickModesSection: some View {
        Section("Quick Modes") {
            ModeButton(
                title: "💻 Coding Mode",
                description: "Focused on software development and file editing",
                color: .blue
            ) {
                selectQuickMode(instructions: AgentSystemPrompt.codingMode)
            }
            ModeButton(
                title: "🔍 Research Mode",
                description: "Heavy web search and information synthesis",
                color: .green
            ) {
                selectQuickMode(instructions: AgentSystemPrompt.researchMode)
            }
            ModeButton(
                title: "⚙️ System Mode",
                description: "Full system access for admin tasks",
                color: .orange
            ) {
                selectQuickMode(instructions: AgentSystemPrompt.systemMode)
            }
        }
    }

    @ViewBuilder
    private var conversationDataSection: some View {
        Section("Conversation Data") {
            Button(role: .destructive) {
                showingResetConfirm = true
            } label: {
                Label("Clear Conversation History", systemImage: "trash")
            }
            .confirmationDialog("Clear all conversations?", isPresented: $showingResetConfirm, titleVisibility: .visible) {
                Button("Clear All", role: .destructive) {
                    orchestrator.clearAllConversations()
                }
            }
        }
    }

    private var tieringStrategyDescription: String {
        switch autoTieringStrategy {
        case .balanced:
            return "Balanced: On-device (0–3.2k tokens) -> Local Ollama (3.2k–32k tokens) -> Cloud Gemini (>32k tokens & Vision). Preserves Gemini API quota while preventing local resource exhaustion on massive tasks."
        case .cloudFirst:
            return "Performance First: On-device (0–3.2k tokens) -> Cloud Gemini (>3.2k tokens & Vision) -> Ollama (offline fallback). Prioritizes maximum speed, uses cloud API quota."
        case .localFirst:
            return "Local First: On-device (0–3.2k tokens) -> Local Ollama (>3.2k tokens). Keeps all tasks strictly local."
        }
    }

    private var modelPrivacyText: String {
        switch orchestrator.modelPreference {
        case .autoPicker: return "Auto (Native AFM 3 → Cloud Gemini Flash → Local Ollama)"
        case .localSystem: return "On-device (private, offline)"
        case .privateCloud: return "Apple Private Cloud Compute (encrypted)"
        case .cloudGemini: return "Google Gemini Cloud Service"
        case .localOllama: return "Local Ollama Service"
        case .localMLX: return "Local MLX-LM Server"
        case .hybrid: return "Hybrid (On-device & PCC fallback)"
        }
    }
    
    private var modelPrivacyIcon: String {
        switch orchestrator.modelPreference {
        case .autoPicker: return "sparkles"
        case .localSystem: return "lock.shield"
        case .privateCloud: return "lock.icloud"
        case .cloudGemini: return "icloud"
        case .localOllama: return "cpu"
        case .localMLX: return "memorychip"
        case .hybrid: return "lock.icloud"
        }
    }

    private func selectQuickMode(instructions: String) {
        pendingQuickModeAction = {
            localInstructions = instructions
            orchestrator.updateInstructions(instructions)
        }
        showingQuickModeConfirm = true
    }
}

// MARK: - Mode Button

struct ModeButton: View {
    let title: String
    let description: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(description)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }
}

struct CollaborativeServerSettingsSection: View {
    @AppStorage("apex.collaborativeServerEnabled") private var collaborativeServerEnabled: Bool = false
    // Default 1340: the daemon-mode ApexGatewayServer binds 1337
    // (AUDIT_2026-09-28 §3.2.19) — sharing the port caused silent bind failures.
    @AppStorage("apex.collaborativeServerPort") private var collaborativeServerPort: Int = 1340
    @AppStorage("apex.lanModeEnabled") private var lanModeEnabled: Bool = false
    @State private var collabToken: String = ""
    @State private var activeInviteCode: String = ""
    
    private var collaborativeServerURL: URL? {
        let serverURLString: String
        if lanModeEnabled {
            let code = activeInviteCode.isEmpty ? CollaborativeServer.issueInviteCode() : activeInviteCode
            serverURLString = "http://localhost:\(collaborativeServerPort)/api/redeem?code=\(code)"
        } else {
            serverURLString = "http://localhost:\(collaborativeServerPort)"
        }
        return URL(string: serverURLString)
    }

    private func openAccessAuditLog() {
        let fm = FileManager.default
        let logFileURL = ApexAgentStoragePaths.collaborationLogs.appendingPathComponent("collab-access.log")
        if fm.fileExists(atPath: logFileURL.path) {
            NSWorkspace.shared.open(logFileURL)
        }
    }

    @ViewBuilder
    var body: some View {
        Toggle(isOn: $collaborativeServerEnabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Enable Collaborative Server")
                Text("Allow authorized team members and agents on your local network to collaborate.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }
        .onChange(of: collaborativeServerEnabled) { _, newValue in
            if newValue {
                CollaborativeServer.shared.start(port: UInt16(collaborativeServerPort))
            } else {
                CollaborativeServer.shared.stop()
            }
        }
        .onAppear {
            collabToken = ModelRegistry.collabToken()
            if lanModeEnabled && activeInviteCode.isEmpty {
                activeInviteCode = CollaborativeServer.issueInviteCode()
            }
        }
        .onChange(of: collabToken) { _, newValue in
            ModelRegistry.setCollabToken(newValue)
        }

        if collaborativeServerEnabled {
            HStack {
                Text("Server Port")
                Spacer()
                TextField("Port", value: $collaborativeServerPort, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .onChange(of: collaborativeServerPort) { _, newPort in
                        if collaborativeServerEnabled {
                            CollaborativeServer.shared.stop()
                            CollaborativeServer.shared.start(port: UInt16(newPort))
                        }
                    }
            }

            Toggle(isOn: $lanModeEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Require Authentication Token (LAN Mode)")
                    Text("Only clients presenting the secret token can connect.")
                        .font(AppTheme.Font.caption(11))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
            }
            .onChange(of: lanModeEnabled) { _, newValue in
                if newValue {
                    activeInviteCode = CollaborativeServer.issueInviteCode()
                }
            }

            if lanModeEnabled {
                HStack {
                    Text("Auth Token")
                    Spacer()
                    Text(collabToken.isEmpty ? "None" : collabToken)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(AppTheme.Palette.textPrimary)
                        .contextMenu {
                            Button("Copy Token") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(collabToken, forType: .string)
                            }
                        }
                    
                    Button(action: {
                        let newToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
                        collabToken = String(newToken)
                        if lanModeEnabled {
                            activeInviteCode = CollaborativeServer.issueInviteCode()
                        }
                        if collaborativeServerEnabled {
                            CollaborativeServer.shared.stop()
                            CollaborativeServer.shared.start(port: UInt16(collaborativeServerPort))
                        }
                    }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("Regenerate Token")
                }
            }

            if let serverURL = collaborativeServerURL {
                Link(destination: serverURL) {
                    HStack {
                        Label("Open Collaboration Dashboard", systemImage: "safari")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10))
                    }
                }
                .simultaneousGesture(TapGesture().onEnded {
                    if lanModeEnabled {
                        activeInviteCode = CollaborativeServer.issueInviteCode()
                    }
                })
            }

            Button(action: openAccessAuditLog) {
                HStack {
                    Label("View Access Audit Log", systemImage: "doc.text.magnifyingglass")
                    Spacer()
                }
            }
        }
    }
}
    
extension SettingsView {
    @MainActor
    fileprivate func startSandboxStatusPolling() {
        sandboxPollTask?.cancel()
        sandboxPollTask = Task {
            while !Task.isCancelled {
                if let manager = ContainerBridge.shared {
                    let desc = manager.stateDescription
                    self.sandboxStateDescription = desc
                    self.isSandboxRunning = desc == "Sandbox Running"
                    self.isSandboxTransitioning = desc.contains("...") || desc.contains("Downloading") || desc.contains("Pulling")
                } else {
                    self.sandboxStateDescription = "Sandbox unavailable"
                    self.isSandboxRunning = false
                    self.isSandboxTransitioning = false
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @MainActor
    fileprivate func refreshDaemonStatus() {
        let controller = LaunchAgentController()
        self.isDaemonInstalled = controller.isInstalled
    }

    @MainActor
    fileprivate func refreshAlwaysAllowKeys() {
        self.alwaysAllowKeys = UserDefaults.standard.stringArray(forKey: "apex.alwaysAllowKeys") ?? []
    }

    @MainActor
    fileprivate func toggleDaemon() {
        let controller = LaunchAgentController()
        if isDaemonInstalled {
            controller.bootoutNow()
            _ = try? controller.uninstall()
        } else {
            let appPath = Bundle.main.bundlePath
            let execPath = Bundle.main.executablePath ?? "\(appPath)/Contents/MacOS/ApexAgent"
            _ = try? controller.install(programPath: execPath)
            controller.bootstrapNow()
        }
        refreshDaemonStatus()
    }

    @MainActor
    fileprivate func revokeKey(_ key: String) {
        var keys = UserDefaults.standard.stringArray(forKey: "apex.alwaysAllowKeys") ?? []
        keys.removeAll { $0 == key }
        UserDefaults.standard.set(keys, forKey: "apex.alwaysAllowKeys")
        refreshAlwaysAllowKeys()
    }
}

struct A2ASettingsSection: View {
    @AppStorage("apex.a2aServerEnabled") private var a2aServerEnabled: Bool = false
    @AppStorage("apex.a2aDiscoveryEnabled") private var a2aDiscoveryEnabled: Bool = false
    @State private var discoveredCount = 0

    var body: some View {
        Toggle(isOn: $a2aServerEnabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Enable A2A Server (port 1338)")
                Text("Allows other agents to connect to this instance via Agent-to-Agent protocol.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }
        .onChange(of: a2aServerEnabled) { _, newValue in
            if newValue {
                try? A2AServer.shared.start()
            } else {
                A2AServer.shared.stop()
            }
        }
        
        Toggle(isOn: $a2aDiscoveryEnabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Enable Peer Discovery (Bonjour)")
                Text("Discover other A2A-capable agents on the local network.")
                    .font(AppTheme.Font.caption(11))
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            }
        }
        .onChange(of: a2aDiscoveryEnabled) { _, newValue in
            if newValue {
                let serviceName = "ApexAgent-\(UUID().uuidString.prefix(4))"
                try? A2APeerDiscovery.shared.startDiscovery(serviceName: serviceName)
            } else {
                A2APeerDiscovery.shared.stopDiscovery()
            }
        }
        
        if a2aDiscoveryEnabled {
            Text("\(discoveredCount) peers found")
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)
                .onAppear { discoveredCount = A2APeerDiscovery.shared.discoveredPeers.count }
                .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                    discoveredCount = A2APeerDiscovery.shared.discoveredPeers.count
                }
        }
    }
}

// MARK: - Cognitive Memory Settings Section

struct CognitiveMemorySettingsSection: View {
    @AppStorage("apex.memory.episodicEnabled") private var episodicEnabled: Bool = true
    @AppStorage("apex.memory.compactionThreshold") private var compactionThreshold: Int = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Episodic Memory Recording", isOn: $episodicEnabled)
                .font(AppTheme.Font.headline(12, weight: .semibold))
            
            Text("Persists timestamped events, summaries, and agent interactions across sessions in ~/.apex/memory.")
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)

            Stepper("Auto-compaction turn threshold: \(compactionThreshold)", value: $compactionThreshold, in: 8...64, step: 4)
                .font(AppTheme.Font.caption(11))

            HStack {
                Text("Storage Location: ~/.apex/memory/")
                    .font(AppTheme.Font.mono(11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Folder") {
                    let url = ApexAgentStoragePaths.directory("memory")
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    }
                    NSWorkspace.shared.open(url)
                }
                .font(AppTheme.Font.caption(11))
            }
        }
        .padding(.vertical, AppTheme.Spacing.xs)
    }
}

// MARK: - Enterprise Security Settings Section

struct EnterpriseSecuritySettingsSection: View {
    @AppStorage("apex.security.strictContainerOnly") private var strictContainerOnly: Bool = false
    @AppStorage("apex.security.requireGrantForP2P") private var requireGrantForP2P: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Strict Isolation for External Scripts", isOn: $strictContainerOnly)
                .font(AppTheme.Font.headline(12, weight: .semibold))
            
            Text("Forces all bash scripts and MCP binary executions to run inside isolated micro-virtualized sandboxes.")
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)

            Toggle("Enforce Peer-to-Peer Agent Authorization Grants", isOn: $requireGrantForP2P)
                .font(AppTheme.Font.headline(12, weight: .semibold))

            Text("Requires user approval before any bot can send dynamic @mentions or task handoffs to another bot.")
                .font(AppTheme.Font.caption(11))
                .foregroundStyle(AppTheme.Palette.textSecondary)
        }
        .padding(.vertical, AppTheme.Spacing.xs)
    }
}



// MARK: - Telegram setup check (does not connect a messaging channel)

struct TelegramBotIdentity: Decodable, Equatable, Sendable {
    let id: Int64
    let username: String
    fileprivate let isBot: Bool

    enum CodingKeys: String, CodingKey {
        case id, username
        case isBot = "is_bot"
    }
}

enum TelegramIdentityCheck {
    enum Failure: LocalizedError, Equatable {
        case invalidToken, rejected, unavailable, invalidResponse

        var errorDescription: String? {
            switch self {
            case .invalidToken: "Enter a Telegram bot token."
            case .rejected: "Telegram rejected this bot token."
            case .unavailable: "The Telegram identity check could not complete."
            case .invalidResponse: "Telegram did not return a valid bot identity."
            }
        }
    }

    private struct Envelope: Decodable {
        let ok: Bool
        let result: TelegramBotIdentity?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func verify(token: String) async throws -> TelegramBotIdentity {
        try await readIdentity(from: request(for: token))
    }

    static func request(for input: String) throws -> URLRequest {
        let token = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = token.split(separator: ":", omittingEmptySubsequences: false)
        guard token.utf8.count <= 256, fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty,
              fields[0].utf8.allSatisfy({ (48...57).contains($0) }),
              fields[1].utf8.allSatisfy(isIdentifierByte),
              let url = URL(string: "https://api.telegram.org/bot\(token)/getMe")
        else { throw Failure.invalidToken }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // The UI calls verify(token:) only. This internal HTTP boundary is also
    // exercised against local sockets without a Telegram token or account.
    static func readIdentity(from request: URLRequest) async throws -> TelegramBotIdentity {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
            if http.statusCode == 401 || http.statusCode == 403 { throw Failure.rejected }
            guard http.statusCode == 200 else { throw Failure.unavailable }
            let limit = 16_384
            guard http.expectedContentLength <= Int64(limit) else { throw Failure.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw Failure.invalidResponse }
                data.append(byte)
            }

            guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
                  envelope.ok, let identity = envelope.result, identity.isBot, identity.id > 0,
                  (1...64).contains(identity.username.utf8.count),
                  identity.username.utf8.allSatisfy(isIdentifierByte)
            else { throw Failure.invalidResponse }
            return identity
        } catch let failure as Failure {
            throw failure
        } catch {
            // Foundation errors may embed the token-bearing URL. Never surface them.
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) ||
        (97...122).contains(byte) || byte == 45 || byte == 95
    }
}

private struct TelegramIdentitySettingsSection: View {
    @State private var token = ""
    @State private var lookup: Task<Void, Never>?
    @State private var status: String?

    var body: some View {
        Section("Telegram Bot Setup") {
            Text("Check which bot a token belongs to. This sends the token to Telegram once. ApexAgent does not save it, read chats, or send messages.")
                .foregroundStyle(.secondary)
            SecureField("Telegram bot token", text: $token)
                .disabled(lookup != nil)
                .onChange(of: token) { _, value in
                    if !value.isEmpty { status = nil }
                }
            Button("Verify Bot Identity", action: verify)
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || lookup != nil)
            if let status { Text(verbatim: status) }
        }
        .onDisappear {
            lookup?.cancel()
            lookup = nil
            token = ""
            status = nil
        }
    }

    private func verify() {
        let submitted = token
        token = ""
        status = "Checking Telegram…"
        lookup = Task { @MainActor in
            let result: String
            do {
                let identity = try await TelegramIdentityCheck.verify(token: submitted)
                result = "Verified @\(identity.username) (bot ID \(identity.id))."
            } catch let failure as TelegramIdentityCheck.Failure {
                result = failure.localizedDescription
            } catch {
                result = "The Telegram identity check could not complete."
            }
            guard !Task.isCancelled else { return }
            status = result
            lookup = nil
        }
    }
}
