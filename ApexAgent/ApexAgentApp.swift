import AppKit
import Carbon
import CoreSpotlight
import Darwin
import Foundation
import FoundationModels
import Intents
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import SharedKit
import os

@MainActor
public struct ApexAgentApp: App {
    let orchestrator = AppDelegate.sharedOrchestrator
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var botManager: BotManager
    @State private var spaceManager = SpaceManager.shared
    let computer: Computer
    @State private var skillManager = SkillManager.shared
    @State private var routineManager = RoutineManager.shared
    @Environment(\.openWindow) private var openWindow

    private var isTestMode: Bool {
        ProcessInfo.processInfo.environment["APEX_TEST_MODE"] == "1"
    }

    public init() {
        self.computer = Computer()
        let bm = BotManager(orchestrator: orchestrator, computer: computer)
        self.botManager = bm
        orchestrator.botManager = bm
        SpaceManager.shared.orchestrator = orchestrator
        SpaceManager.shared.botManager = bm
        ContainerBridge.shared = ContainerManager.shared
        let args = CommandLine.arguments
        if args.contains("--memory-verify") || args.contains("memory-verify") {
            let result = SpaceMemoryLiveVerifier.runVerification(writeLogTo: "runs/issue83/live-verify.log")
            AppLog.info(.app, result.output)
            fputs("\(result.output)\n", Darwin.stdout)
            exit(result.passed ? 0 : 1)
        }
        if args.contains("--proactive-verify") || args.contains("proactive-verify") {
            let sema = DispatchSemaphore(value: 0)
            Task.detached {
                let result = await ProactiveInitiativeLiveVerifier.runVerification(writeLogTo: "runs/issue78/live-verify.log")
                AppLog.info(.app, result.output)
                fputs("\(result.output)\n", Darwin.stdout)
                exit(result.passed ? 0 : 1)
            }
            sema.wait()
        }
        if args.contains("--personal-context-verify") || args.contains("personal-context-verify") {
            let sema = DispatchSemaphore(value: 0)
            Task.detached {
                let result = await PersonalContextIndexLiveVerifier.runVerification(writeLogTo: "runs/issue85/live-verify.log")
                AppLog.info(.app, result.output)
                fputs("\(result.output)\n", Darwin.stdout)
                exit(result.passed ? 0 : 1)
            }
            sema.wait()
        }
        // Attempt to connect to background daemon gateway if explicitly requested or reachable.
        // Probing reachability avoids Network.framework ECONNREFUSED socket error noise when
        // running in standalone GUI mode without the daemon.
        Task { @MainActor in
            let shouldConnect = UserDefaults.standard.bool(forKey: "apex.connectGateway")
                || args.contains("--connect-gateway")
            if shouldConnect || ApexGatewayClient.isServerReachable() {
                ApexGatewayClient.shared.connect()
            }
        }
    }

    public var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(orchestrator)
                .environment(botManager)
                .environment(spaceManager)
                .environment(computer)
                .environment(\.skillManager, skillManager)
                .environment(routineManager)
                .frame(minWidth: 960, minHeight: 640)
                .onAppear {
                    GlobalCommandPaletteController.shared.registerHotKey()
                }
                .onOpenURL { url in
                    _ = DeepLinkNavigationState.shared.handle(url)
                }
                .onContinueUserActivity(CSSearchableItemActionType) { userActivity in
                    if let uniqueIdentifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                        _ = SpotlightIndexer.handleSpotlightActivation(uniqueIdentifier: uniqueIdentifier)
                    }
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .modelContainer(
            for: [Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self, Skill.self, Routine.self, BotProfile.self, SpaceModel.self, SpaceParticipant.self, SpaceChannel.self, SpaceMessage.self, SpacePage.self, SpacePageProposal.self],
            inMemory: isTestMode
        )
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Conversation") {
                    botManager.activeBotId = nil
                    spaceManager.activeSpaceId = nil
                    ShortcutRegistry.shared.dispatch(.newChat, orchestrator: orchestrator)
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandGroup(after: .toolbar) {
                Button("Command Palette…") {
                    ShortcutRegistry.shared.dispatch(.commandPalette, orchestrator: orchestrator)
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("System Diagnostics…") {
                    ShortcutRegistry.shared.dispatch(.showDiagnostics, orchestrator: orchestrator)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("Run Verification…") {
                    ShortcutRegistry.shared.dispatch(.showVerification, orchestrator: orchestrator)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }

            CommandMenu("Browser Privacy") {
                Button("Pause Browser Automation") {
                    BrowserManager.shared.pauseAutomation()
                }
                Button("Resume Browser Automation") {
                    BrowserManager.shared.resumeAutomation()
                }
            }

            CommandMenu("Go") {
                Button("Local Meeting Notes…") {
                    openWindow(id: LocalMeetingNotesView.windowID)
                }

                Button("Routines") {
                    ShortcutRegistry.shared.dispatch(.goRoutines, orchestrator: orchestrator)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Skills") {
                    ShortcutRegistry.shared.dispatch(.goSkills, orchestrator: orchestrator)
                }
                .keyboardShortcut("2", modifiers: .command)

            }

            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    if #available(macOS 14.0, *) {
                        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                    } else {
                        NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
                    }
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(replacing: .help) {
                Button("Apex Agent Documentation & Guide") {
                    if let url = URL(string: "https://github.com/dboone323/ApexAgent#readme") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .keyboardShortcut("/", modifiers: [.command, .shift])

                Button("Report an Issue…") {
                    if let url = URL(string: "https://github.com/dboone323/ApexAgent/issues") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }

        Window("Local Meeting Notes", id: LocalMeetingNotesView.windowID) {
            LocalMeetingNotesView()
        }

        Settings {
            SettingsView()
                .environment(orchestrator)
                .environment(botManager)
                .environment(spaceManager)
                .environment(computer)
                .environment(\.skillManager, skillManager)
                .environment(skillManager)
                .environment(routineManager)
                .modelContainer(
                    for: [Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self, Skill.self, Routine.self, BotProfile.self, SpaceModel.self, SpaceParticipant.self, SpaceChannel.self, SpaceMessage.self, SpacePage.self, SpacePageProposal.self],
                    inMemory: isTestMode
                )
        }
    }
}

/// A bounded, deterministic preview. Treat the note text as data, never an
/// instruction to an agent. Nothing here records audio, saves, or sends notes.
enum LocalMeetingNotes {
    static let maximumBytes = 65_536
    static let maximumItems = 100
    enum ParseError: Error, Equatable { case tooLong, tooManyItems }

    enum ImportError: LocalizedError, Equatable {
        case unsupportedFile, tooLong, encoding, empty, unreadable

        var errorDescription: String? {
            switch self {
            case .unsupportedFile: "Choose a regular .txt file already available on a local volume."
            case .tooLong: "Choose a transcript of 64 KiB or less."
            case .encoding: "The transcript must be UTF-8 plain text."
            case .empty: "The transcript is empty."
            case .unreadable: "The transcript could not be read."
            }
        }
    }

    static func importTranscript(from url: URL) async throws -> String {
        let worker = Task.detached(priority: .userInitiated) { try readTranscript(from: url) }
        return try await withTaskCancellationHandler {
            let transcript = try await worker.value
            try Task.checkCancellation()
            return transcript
        } onCancel: {
            worker.cancel()
        }
    }

    private static func readTranscript(from url: URL) throws -> String {
        guard url.isFileURL, url.pathExtension.lowercased() == "txt" else {
            throw ImportError.unsupportedFile
        }
        let hasScope = url.startAccessingSecurityScopedResource()
        defer { if hasScope { url.stopAccessingSecurityScopedResource() } }

        // No implicit placeholder hydration, final-component symlinks, or
        // blocking opens of special files. Verify the opened file before reading.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EVTONLY)
        guard fd >= 0 else { throw ImportError.unsupportedFile }
        defer { _ = Darwin.close(fd) }
        var attributes = stat()
        var volume = statfs()
        guard Darwin.fstat(fd, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_flags & UInt32(SF_DATALESS) == 0,
              Darwin.fstatfs(fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ImportError.unsupportedFile
        }
        guard attributes.st_size <= off_t(maximumBytes) else { throw ImportError.tooLong }

        try Task.checkCancellation()
        let readerFD = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard readerFD >= 0 else { throw ImportError.unreadable }
        let file = FileHandle(fileDescriptor: readerFD, closeOnDealloc: true)
        defer { try? file.close() }
        var opened = stat()
        guard Darwin.fstat(readerFD, &opened) == 0, opened.st_dev == attributes.st_dev,
              opened.st_ino == attributes.st_ino,
              opened.st_flags & UInt32(SF_DATALESS) == 0 else { throw ImportError.unsupportedFile }
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw ImportError.tooLong }
        let payload = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        guard !payload.contains(0), let text = String(bytes: payload, encoding: .utf8) else {
            throw ImportError.encoding
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ImportError.empty }
        return text
    }

    static func actionItems(in transcript: String) throws -> [String] {
        guard transcript.utf8.count <= maximumBytes else { throw ParseError.tooLong }
        let labels = ["action item:", "action:", "todo:"]
        var items: [String] = []
        for line in transcript.split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("- ") || text.hasPrefix("* ") || text.hasPrefix("• ") {
                text = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
            guard let label = labels.first(where: { text.lowercased().hasPrefix($0) }) else { continue }
            let item = text.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { continue }
            guard items.count < maximumItems else { throw ParseError.tooManyItems }
            items.append(item)
        }
        return items
    }
}

struct LocalMeetingNotesView: View {
    static let windowID = "local-meeting-notes"
    @State private var transcript = ""
    @State private var items: [String]?
    @State private var validationMessage: String?
    @State private var choosingTranscript = false
    @State private var pendingImport: TranscriptSelection?

    private struct TranscriptSelection {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Local Meeting Notes").font(.title2)
            Text("Paste notes or open a local UTF-8 .txt transcript. Preview lines labeled Action, Action item, or TODO. Nothing is recorded, sent, or saved.")
                .foregroundStyle(.secondary)
            TextEditor(text: $transcript)
                .accessibilityLabel("Meeting transcript or notes")
                .disabled(pendingImport != nil)
                .frame(minHeight: 180)
                .border(Color.secondary.opacity(0.4))
                .onChange(of: transcript) {
                    items = nil
                    validationMessage = nil
                }
            HStack {
                Button("Open Transcript…") { choosingTranscript = true }
                    .disabled(pendingImport != nil)
                Button("Preview Action Items") { preview() }
                    .disabled(pendingImport != nil || transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Clear Notes") {
                    pendingImport = nil
                    transcript = ""
                    items = nil
                    validationMessage = nil
                }
            }
            if let validationMessage {
                Text(validationMessage).foregroundStyle(.secondary)
            }
            if let items {
                if items.isEmpty {
                    Text("No labeled action items found.").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(items.indices, id: \.self) { index in
                                Text(verbatim: items[index]).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 100)
                    .accessibilityLabel("Action item preview")
                }
            }
        }
        .padding()
        .frame(minWidth: 540, minHeight: 330)
        .fileImporter(isPresented: $choosingTranscript, allowedContentTypes: [.plainText]) { result in
            switch result {
            case .success(let url):
                pendingImport = TranscriptSelection(url: url)
            case .failure:
                validationMessage = "The transcript could not be opened."
            }
        }
        .task(id: pendingImport?.id) {
            guard let selection = pendingImport else { return }
            await importTranscript(selection)
        }
    }

    private func importTranscript(_ selection: TranscriptSelection) async {
        do {
            let imported = try await LocalMeetingNotes.importTranscript(from: selection.url)
            guard !Task.isCancelled, pendingImport?.id == selection.id else { return }
            transcript = imported
            items = nil
            validationMessage = nil
        } catch {
            guard !Task.isCancelled, pendingImport?.id == selection.id else { return }
            validationMessage = (error as? LocalMeetingNotes.ImportError)?.errorDescription
                ?? "The transcript could not be read."
        }
        pendingImport = nil
    }

    private func preview() {
        validationMessage = nil
        do {
            items = try LocalMeetingNotes.actionItems(in: transcript)
        } catch {
            items = nil
            validationMessage = "Keep the preview within 64 KiB and 100 labeled action items."
        }
    }
}

@MainActor
public class AppDelegate: NSObject, NSApplicationDelegate, OrchestratorProvider {
    public static var sharedOrchestrator = AgentOrchestrator()
    var orchestrator: AgentOrchestrator {
        return AppDelegate.sharedOrchestrator
    }
    var dataBus: AppGroupDataBus {
        return AppGroupDataBus.shared
    }

    func sessionForAgent(
        agent: RegisteredAgent,
        preference: AgentModelPreference,
        instructions: String,
        allowedTools: [String],
        toolCallingMode: GenerationOptions.ToolCallingMode,
        reasoningLevel: ContextOptions.ReasoningLevel?,
        maxResponseTokens: Int?,
        history: Transcript?
    ) -> LanguageModelSession? {
        orchestrator.sessionForAgent(
            agent: agent,
            preference: preference,
            instructions: instructions,
            allowedTools: allowedTools,
            toolCallingMode: toolCallingMode,
            reasoningLevel: reasoningLevel,
            maxResponseTokens: maxResponseTokens,
            history: history
        )
    }

    var statusItem: NSStatusItem?
    private var webhookServer: WebhookServer?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        MetricDiagnosticsCenter.shared.start()
        setupStatusItem()
        setupGlobalHotkey()
        setupShortcuts()
        setupSpotlight()
        Task.detached(priority: .utility) {
            Self.checkFMCLIAvailability()
        }
        startWebhookReceiverIfPossible()
    }

    /// Handles macOS standard Help menu and shortcut (⌘?) routing to official documentation.
    @IBAction public func showHelp(_ sender: Any?) {
        if let url = URL(string: "https://github.com/dboone323/ApexAgent#readme") {
            NSWorkspace.shared.open(url)
        }
    }

    /// O5: serve .webhook routines while the GUI runs. If the port is taken
    /// (e.g. the daemon is already bound), its receiver covers us — non-fatal.
    private func startWebhookReceiverIfPossible() {
        let manager = WebhookManager.shared
        let server = WebhookServer(manager: manager)
        do {
            try server.start(preferredPort: 1338)
            self.webhookServer = server
        } catch {
            AppLog.error(.app, "WebhookServer: port 1338 unavailable (daemon may be running): \(error)")
        }
    }

    nonisolated private static func checkFMCLIAvailability() {
        let fmPath = "/usr/bin/fm"
        guard FileManager.default.isExecutableFile(atPath: fmPath) else {
            return
        }
        // Probe that `fm` actually responds (it is gated behind `sudo fm license` on macOS 27).
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fmPath)
        process.arguments = ["available"]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                UserDefaults.standard.set(true, forKey: "apex.fmCLIAvailable")
            } else {
                UserDefaults.standard.set(false, forKey: "apex.fmCLIAvailable")
            }
        } catch {
            UserDefaults.standard.set(false, forKey: "apex.fmCLIAvailable")
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Apex Agent")
            let menu = NSMenu()
            menu.addItem(NSMenuItem(title: "Open Apex Agent", action: #selector(openApp), keyEquivalent: ""))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
            statusItem?.menu = menu
        }
    }

    @objc private func openApp() {
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupGlobalHotkey() {
        // Option + Space hotkey handled via Carbon EventHotKey in GlobalCommandPaletteController
    }

    private func setupShortcuts() {
        // App Intents / Shortcuts integration
    }

    private func setupSpotlight() {
        CSSearchableIndex.default().deleteAllSearchableItems { _ in }
    }
}

extension AppDelegate {
    @MainActor
    public static func runCLIMode(prompt: String, allowTools: Bool = false) async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)
        AppLog.info(.app, "=== RUNNING CLI TEST ===")
        AppLog.info(.app, "Prompt: \(prompt)")

        let orchestrator = AgentOrchestrator()
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        orchestrator.botManager = botManager
        orchestrator.toolCallingMode = allowTools ? .auto : .disabled

        do {
            let schema = Schema([
                Conversation.self, Message.self, AgentMemory.self, AppPermissions.self,
                ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self,
                ReviewSession.self, Skill.self, Routine.self, BotProfile.self, SpaceModel.self,
                SpaceParticipant.self, SpaceChannel.self, SpaceMessage.self, SpacePage.self, SpacePageProposal.self
            ])
            let isTestMode = ProcessInfo.processInfo.environment["APEX_TEST_MODE"] == "1"
            let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: isTestMode)
            let container = try ModelContainer(for: schema, configurations: [configuration])
            let mainContext = ModelContext(container)
            orchestrator.modelContext = mainContext
            botManager.modelContext = mainContext
            botManager.loadBotsFromDisk()
            if let url = container.configurations.first?.url {
                AppLog.info(.app, "🧠 SwiftData Store URL: \(url.path)")
            }
        } catch {
            AppLog.error(.app, "⚠️ Failed to initialize SwiftData model context: \(error)")
        }

        try? await Task.sleep(for: .seconds(1))

        await orchestrator.sendMessageAndWait(prompt)

        AppLog.info(.app, "\n=== TOOL EVENTS ===")
        if orchestrator.toolEvents.isEmpty {
            AppLog.info(.app, "No tools called.")
        } else {
            for event in orchestrator.toolEvents.reversed() {
                AppLog.info(.app, "Tool: \(event.toolName)")
                AppLog.info(.app, "Args: \(event.arguments)")
                AppLog.info(.app, "Result: \(event.result ?? "nil")")
                AppLog.info(.app, "Status: \(event.status)")
                AppLog.info(.app, "-------------------")
            }
        }

        AppLog.info(.app, "\n=== FINAL RESPONSE ===")
        if let lastMessage = orchestrator.messages.last(where: { $0.role == .assistant }) {
            AppLog.info(.app, lastMessage.content)
        } else {
            AppLog.info(.app, "No response received")
        }
        AppLog.info(.app, "=======================")
    }
}

@MainActor
public func runDaemonMode() async {
    AppLog.info(.app, "=== RUNNING DAEMON MODE ===")
    let orchestrator = AgentOrchestrator()
    let mainContext: ModelContext?
    do {
        let container = try ModelContainer(for: Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self, Skill.self, Routine.self, BotProfile.self, SpaceModel.self, SpaceParticipant.self, SpaceChannel.self, SpaceMessage.self, SpacePage.self, SpacePageProposal.self)
        let context = ModelContext(container)
        mainContext = context
        orchestrator.modelContext = context
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        orchestrator.botManager = botManager
        botManager.modelContext = context
        botManager.loadBotsFromDisk()
        RoutineManager.shared.modelContext = context
        RoutineManager.shared.botManager = botManager
        RoutineManager.shared.loadRoutines()
        RoutineManager.shared.startScheduledRoutines()
        if let url = container.configurations.first?.url {
            AppLog.info(.app, "🧠 SwiftData Store URL: \(url.path)")
        }
    } catch {
        AppLog.error(.app, "⚠️ Failed to initialize SwiftData model context: \(error)")
        mainContext = nil
    }

    let server = ApexGatewayServer(port: 1337, orchestrator: orchestrator)
    let isRunning = OSAllocatedUnfairLock<Bool>(initialState: true)

    // Install POSIX signal handlers (SIGTERM / SIGINT) for graceful shutdown on logout or launchctl bootout
    DaemonSignalHandler.shared.install { @MainActor sig in
        AppLog.info(.app, "💾 Flushing SwiftData context and stopping daemon routines for signal \(sig)...")
        try? mainContext?.save()
        RoutineManager.shared.stopScheduledRoutines()
        server.stop()
        isRunning.withLock { $0 = false }
    }

    do {
        try server.start()
        AppLog.info(.app, "🚀 ApexGatewayServer started on port 1337")
        try? await Task.sleep(for: .seconds(1))
        while isRunning.withLock({ $0 }) {
            try? await Task.sleep(for: .seconds(1))
        }
        AppLog.info(.app, "🏁 Graceful daemon shutdown complete.")
    } catch {
        AppLog.error(.app, "⚠️ Failed to start daemon server: \(error)")
        exit(1)
    }
}

@MainActor
public func runSpaceCLIMode(subcommandArgs: [String]) async {
    let printOut: (String) -> Void = { msg in
        fputs("\(msg)\n", Darwin.stdout)
    }
    let printErr: (String) -> Void = { msg in
        fputs("\(msg)\n", Darwin.stderr)
    }

    AppLog.info(.app, "=== RUNNING SPACE CLI MODE ===")
    let orchestrator = AgentOrchestrator()
    do {
        let container = try ModelContainer(for: Conversation.self, Message.self, AgentMemory.self, AppPermissions.self, ProjectModel.self, TaskModel.self, SprintModel.self, CodeIssueModel.self, ReviewSession.self, Skill.self, Routine.self, BotProfile.self, SpaceModel.self, SpaceParticipant.self, SpaceChannel.self, SpaceMessage.self, SpacePage.self, SpacePageProposal.self)
        let mainContext = ModelContext(container)
        orchestrator.modelContext = mainContext
        let computer = Computer()
        let botManager = BotManager(orchestrator: orchestrator, computer: computer)
        orchestrator.botManager = botManager
        botManager.modelContext = mainContext
        botManager.loadBotsFromDisk()
        SpaceManager.shared.modelContext = mainContext
        SpaceManager.shared.orchestrator = orchestrator
        SpaceManager.shared.botManager = botManager
        SpaceManager.shared.loadSpacesFromDisk()
    } catch {
        AppLog.error(.app, "⚠️ Failed to initialize SwiftData model context: \(error). Falling back to resilient container.")
        if let fallback = try? SpaceModelMigrationGate.buildResilientModelContainer(inMemory: true) {
            let context = ModelContext(fallback)
            orchestrator.modelContext = context
            let computer = Computer()
            let botManager = BotManager(orchestrator: orchestrator, computer: computer)
            orchestrator.botManager = botManager
            botManager.modelContext = context
            botManager.loadBotsFromDisk()
            SpaceManager.shared.modelContext = context
            SpaceManager.shared.orchestrator = orchestrator
            SpaceManager.shared.botManager = botManager
            SpaceManager.shared.loadSpacesFromDisk()
        }
    }

    if subcommandArgs.isEmpty || subcommandArgs.contains("list") {
        printOut("Spaces (\(SpaceManager.shared.spaces.count)):")
        for space in SpaceManager.shared.spaces {
            printOut("- \(space.name) (ID: \(space.id), Workspace: \(space.workspacePath), Channels: \(space.channels.count), Humans: \(space.humanParticipants.count), Bots: \(space.agentParticipants.count))")
        }
    } else if let createIdx = subcommandArgs.firstIndex(of: "create"), createIdx + 1 < subcommandArgs.count {
        let name = subcommandArgs[createIdx + 1]
        var wsPath: String? = nil
        if let wsIdx = subcommandArgs.firstIndex(of: "--workspace"), wsIdx + 1 < subcommandArgs.count {
            wsPath = subcommandArgs[wsIdx + 1]
        }
        let space = SpaceManager.shared.createSpace(name: name, workspacePath: wsPath)
        printOut("Created Space '\(space.name)' (ID: \(space.id), Workspace: \(space.workspacePath))")
    } else if let memIdx = subcommandArgs.firstIndex(of: "memory"), memIdx + 1 < subcommandArgs.count {
        let spaceName = subcommandArgs[memIdx + 1]
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        if let setIdx = subcommandArgs.firstIndex(of: "--set"), setIdx + 1 < subcommandArgs.count {
            let newContent = subcommandArgs[(setIdx + 1)...].joined(separator: " ")
            try? SpaceMemoryTierManager.shared.saveCuratedMemory(newContent, for: space)
            printOut("Updated MEMORY.md for '\(space.name)':\n\(newContent)")
        } else {
            let content = SpaceMemoryTierManager.shared.loadCuratedMemory(for: space) ?? "(empty)"
            printOut("MEMORY.md for '\(space.name)' (\(space.memoryFilePath)):\n\(content)")
        }
    } else if let personaIdx = subcommandArgs.firstIndex(of: "persona"), personaIdx + 1 < subcommandArgs.count {
        let spaceName = subcommandArgs[personaIdx + 1]
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        if let setIdx = subcommandArgs.firstIndex(of: "--set"), setIdx + 1 < subcommandArgs.count {
            let newContent = subcommandArgs[(setIdx + 1)...].joined(separator: " ")
            try? SpaceMemoryTierManager.shared.savePersona(newContent, for: space)
            printOut("Updated PERSONA.md for '\(space.name)':\n\(newContent)")
        } else {
            let content = SpaceMemoryTierManager.shared.loadPersona(for: space) ?? "(empty)"
            printOut("PERSONA.md for '\(space.name)' (\(space.personaFilePath)):\n\(content)")
        }
    } else if let userIdx = subcommandArgs.firstIndex(of: "user"), userIdx + 1 < subcommandArgs.count {
        let spaceName = subcommandArgs[userIdx + 1]
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        if let setIdx = subcommandArgs.firstIndex(of: "--set"), setIdx + 1 < subcommandArgs.count {
            let newContent = subcommandArgs[(setIdx + 1)...].joined(separator: " ")
            try? SpaceMemoryTierManager.shared.saveUserContext(newContent, for: space)
            printOut("Updated USER.md for '\(space.name)':\n\(newContent)")
        } else {
            let content = SpaceMemoryTierManager.shared.loadUserContext(for: space) ?? "(empty)"
            printOut("USER.md for '\(space.name)' (\(space.userFilePath)):\n\(content)")
        }
    } else if let noteIdx = subcommandArgs.firstIndex(of: "note"), noteIdx + 2 < subcommandArgs.count {
        let spaceName = subcommandArgs[noteIdx + 1]
        let dateStr = subcommandArgs[noteIdx + 2]
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        if let setIdx = subcommandArgs.firstIndex(of: "--set"), setIdx + 1 < subcommandArgs.count {
            let newContent = subcommandArgs[(setIdx + 1)...].joined(separator: " ")
            _ = try? SpaceMemoryTierManager.shared.saveDailyNote(date: dateStr, content: newContent, space: space)
            printOut("Saved daily note \(dateStr) for '\(space.name)':\n\(newContent)")
        } else {
            let content = SpaceMemoryTierManager.shared.getDailyNote(date: dateStr, space: space) ?? "(not found)"
            printOut("Daily note \(dateStr) for '\(space.name)':\n\(content)")
        }
    } else if let notesIdx = subcommandArgs.firstIndex(of: "notes"), notesIdx + 1 < subcommandArgs.count {
        let spaceName = subcommandArgs[notesIdx + 1]
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        let query = (notesIdx + 2 < subcommandArgs.count) ? subcommandArgs[(notesIdx + 2)...].joined(separator: " ") : ""
        let results = SpaceMemoryTierManager.shared.searchDailyNotes(query: query, space: space)
        printOut("Daily notes in '\(space.name)' (query: '\(query)', matches: \(results.count)):")
        for match in results {
            printOut("- [\(match.date)] \(match.title) (score: \(String(format: "%.1f", match.score)))\n  Snippet: \(match.snippet)")
        }
    } else if let searchIdx = subcommandArgs.firstIndex(where: { $0 == "memory-search" || $0 == "search" }), searchIdx + 1 < subcommandArgs.count {
        let remainingArgs = Array(subcommandArgs[(searchIdx + 1)...])
        let space: SpaceModel?
        let query: String
        if let first = remainingArgs.first,
           let matchedSpace = SpaceManager.shared.spaces.first(where: {
               $0.name.localizedCaseInsensitiveCompare(first) == .orderedSame || $0.id.uuidString.hasPrefix(first)
           }) {
            space = matchedSpace
            query = remainingArgs.dropFirst().joined(separator: " ")
        } else {
            space = SpaceManager.shared.activeSpace ?? SpaceManager.shared.spaces.first
            query = remainingArgs.joined(separator: " ")
        }

        printOut("Executing Hybrid Memory Search for: '\(query)'...")
        let results = SpaceMemoryTierManager.shared.hybridSearch(query: query, space: space, limit: 10)
        printOut("Found \(results.count) ranked memory match(es):")
        for (i, r) in results.enumerated() {
            let sPct = Int((r.score * 100).rounded())
            let vPct = Int((r.vectorScore * 100).rounded())
            let kPct = Int((r.keywordScore * 100).rounded())
            printOut("\n[\(i + 1)] Source: \(r.citation) (Score: \(sPct)%, Vector: \(vPct)%, Keyword: \(kPct)%)")
            printOut("Tier: \(r.tier) | File: \(r.filePath) (Lines \(r.startLine)-\(r.endLine))")
            printOut("Content:\n\(r.content)")
        }
    } else if let getIdx = subcommandArgs.firstIndex(where: { $0 == "memory-get" || $0 == "get" }), getIdx + 3 < subcommandArgs.count {
        let filePath = subcommandArgs[getIdx + 1]
        let startLine = Int(subcommandArgs[getIdx + 2]) ?? 1
        let endLine = Int(subcommandArgs[getIdx + 3]) ?? startLine
        let space = SpaceManager.shared.activeSpace ?? SpaceManager.shared.spaces.first

        do {
            let span = try SpaceMemoryTierManager.shared.getExactSpan(
                filePath: filePath,
                startLine: startLine,
                endLine: endLine,
                space: space
            )
            printOut("=== EXACT RETRIEVAL: \(span.citation) ===")
            printOut("File: \(span.filePath) (Lines \(span.startLine)-\(span.endLine) of \(span.totalLinesInFile))")
            printOut("Content:\n\(span.content)")
            printOut("=========================================")
        } catch {
            printErr("Failed to retrieve exact span: \(error.localizedDescription)")
        }
    } else if let flushIdx = subcommandArgs.firstIndex(where: { $0 == "memory-flush" || $0 == "flush" }) {
        let remainingArgs = Array(subcommandArgs[(flushIdx + 1)...])
        let space: SpaceModel?
        let facts: [String]
        var wsOverride: String? = nil
        var dateOverride: String? = nil

        var cleanedArgs: [String] = []
        var i = 0
        while i < remainingArgs.count {
            if remainingArgs[i] == "--workspace" && i + 1 < remainingArgs.count {
                wsOverride = remainingArgs[i + 1]
                i += 2
            } else if remainingArgs[i] == "--date" && i + 1 < remainingArgs.count {
                dateOverride = remainingArgs[i + 1]
                i += 2
            } else {
                cleanedArgs.append(remainingArgs[i])
                i += 1
            }
        }

        if let first = cleanedArgs.first,
           let matchedSpace = SpaceManager.shared.spaces.first(where: {
               $0.name.localizedCaseInsensitiveCompare(first) == .orderedSame || $0.id.uuidString.hasPrefix(first)
           }) {
            space = matchedSpace
            facts = Array(cleanedArgs.dropFirst())
        } else {
            space = SpaceManager.shared.activeSpace ?? SpaceManager.shared.spaces.first
            facts = cleanedArgs
        }

        do {
            let result = try SpaceMemoryTierManager.shared.flushSession(
                explicitFacts: facts.isEmpty ? nil : facts,
                space: space,
                workspacePath: wsOverride,
                date: dateOverride
            )
            printOut("=== MEMORY FLUSH RESULT ===")
            printOut("Facts Flushed: \(result.factsFlushedCount) (Idempotent: \(result.isIdempotent))")
            printOut("Daily Note: \(result.dailyNotePath)")
            for cit in result.dailyCitations {
                printOut("  - \(cit)")
            }
            printOut("Curated Memory: \(result.curatedMemoryPath)")
            for cit in result.curatedCitations {
                printOut("  - \(cit)")
            }
            printOut(result.outputDescription)
            printOut("===========================")
        } catch {
            printErr("Failed to flush session memory: \(error.localizedDescription)")
        }
    } else if let consIdx = subcommandArgs.firstIndex(where: { $0 == "memory-consolidate" || $0 == "consolidate" }) {
        let remainingArgs = Array(subcommandArgs[(consIdx + 1)...])
        let dryRun = remainingArgs.contains("--dry-run")
        var wsOverride: String? = nil
        var targetSpaceName: String? = nil

        var i = 0
        while i < remainingArgs.count {
            if remainingArgs[i] == "--workspace" && i + 1 < remainingArgs.count {
                wsOverride = remainingArgs[i + 1]
                i += 2
            } else if remainingArgs[i] != "--dry-run" && targetSpaceName == nil {
                targetSpaceName = remainingArgs[i]
                i += 1
            } else {
                i += 1
            }
        }

        let space = targetSpaceName.flatMap { name in
            SpaceManager.shared.spaces.first(where: {
                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame || $0.id.uuidString.hasPrefix(name)
            })
        } ?? SpaceManager.shared.activeSpace ?? SpaceManager.shared.spaces.first

        do {
            let diff = try SpaceMemoryTierManager.shared.consolidateMemories(
                space: space,
                workspacePath: wsOverride,
                dryRun: dryRun
            )
            printOut(diff.formattedDiff)
        } catch {
            printErr("Failed to consolidate memory tiers: \(error.localizedDescription)")
        }
    } else if subcommandArgs.contains("memory-verify") || subcommandArgs.contains("--memory-verify") {
        let result = SpaceMemoryLiveVerifier.runVerification(writeLogTo: "runs/issue83/live-verify.log")
        printOut(result.output)
        if !result.passed { exit(1) }
    } else if let runIdx = subcommandArgs.firstIndex(of: "run"), runIdx + 2 < subcommandArgs.count {
        let spaceName = subcommandArgs[runIdx + 1]
        let promptText = subcommandArgs[(runIdx + 2)...].joined(separator: " ")
        guard let space = SpaceManager.shared.spaces.first(where: {
            $0.name.localizedCaseInsensitiveCompare(spaceName) == .orderedSame || $0.id.uuidString.hasPrefix(spaceName)
        }) else {
            printErr("Space '\(spaceName)' not found.")
            return
        }
        SpaceManager.shared.selectSpace(space)
        printOut("Running live turn in Space '\(space.name)'...")
        printOut("Prompt: \(promptText)")
        if let reply = await SpaceManager.shared.runTurnAndWait(prompt: promptText, in: space) {
            printOut("\n=== AGENT RESPONSE [\(reply.senderName)] ===")
            printOut(reply.content)
            printOut("===========================================")
        } else {
            printErr("No response generated from agent.")
        }
    } else if let postIdx = subcommandArgs.firstIndex(of: "post"), postIdx + 2 < subcommandArgs.count {
        let channelName = subcommandArgs[postIdx + 1]
        let messageText = subcommandArgs[postIdx + 2]
        if let space = SpaceManager.shared.spaces.first,
           let channel = space.channels.first(where: { $0.name == channelName }) ?? space.channels.first {
            _ = SpaceManager.shared.postHumanMessage(messageText, in: channel)
            printOut("Posted message to #\(channel.name): \(messageText)")
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
