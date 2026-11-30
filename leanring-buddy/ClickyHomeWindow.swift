//
//  ClickyHomeWindow.swift
//  leanring-buddy
//
//  The Clicky window: a regular macOS window (opened from the menu bar
//  panel) with a sidebar for Chat, Agents, Routines, Connectors, Memory and
//  Settings. Settings live in ClickySettingsView.swift.
//

import AppKit
import Combine
import SwiftUI

enum ClickyHomeTab: String, CaseIterable, Identifiable {
    case chat
    case agents
    case routines
    case connectors
    case memory
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: return "Chat"
        case .agents: return "Agents"
        case .routines: return "Routines"
        case .connectors: return "Connectors"
        case .memory: return "Memory"
        case .settings: return "Settings"
        }
    }

    var systemImageName: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .agents: return "sparkles"
        case .routines: return "clock.arrow.circlepath"
        case .connectors: return "app.connected.to.app.below.fill"
        case .memory: return "brain"
        case .settings: return "gearshape"
        }
    }
}

@MainActor
final class ClickyHomeNavigationState: ObservableObject {
    @Published var selectedTab: ClickyHomeTab = .chat
}

@MainActor
final class ClickyHomeWindowManager: NSObject {
    private var homeWindow: NSWindow?
    private let navigationState = ClickyHomeNavigationState()

    func showHomeWindow(companionManager: CompanionManager, selectedTab: ClickyHomeTab) {
        navigationState.selectedTab = selectedTab

        if homeWindow == nil {
            let rootView = ClickyHomeView(
                companionManager: companionManager,
                settings: ClickySettings.shared,
                agentManager: companionManager.agentManager,
                routineManager: companionManager.routineManager,
                mcpConnectorManager: companionManager.mcpConnectorManager,
                memoryStore: MemoryStore.shared,
                navigationState: navigationState
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1020, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = "Clicky"
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 760, height: 520)
            window.contentView = NSHostingView(rootView: rootView)
            window.center()
            window.setFrameAutosaveName("ClickyHomeWindow")
            homeWindow = window
        }

        // Clicky is a menu bar app, so it has to activate itself for the window to take focus.
        NSApp.activate()
        homeWindow?.makeKeyAndOrderFront(nil)
    }
}

struct ClickyHomeView: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var settings: ClickySettings
    @ObservedObject var agentManager: AgentManager
    @ObservedObject var routineManager: RoutineManager
    @ObservedObject var mcpConnectorManager: MCPConnectorManager
    @ObservedObject var memoryStore: MemoryStore
    @ObservedObject var navigationState: ClickyHomeNavigationState

    var body: some View {
        NavigationSplitView {
            List(ClickyHomeTab.allCases, selection: sidebarSelection) { homeTab in
                Label {
                    HStack {
                        Text(homeTab.title)
                        Spacer()
                        if homeTab == .agents && agentManager.activeJobCount > 0 {
                            Text("\(agentManager.activeJobCount)")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.25)))
                        }
                    }
                } icon: {
                    Image(systemName: homeTab.systemImageName)
                }
                .tag(homeTab)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            Group {
                switch navigationState.selectedTab {
                case .chat:
                    ChatTabView(companionManager: companionManager, settings: settings)
                case .agents:
                    AgentsTabView(agentManager: agentManager, companionManager: companionManager)
                case .routines:
                    RoutinesTabView(routineManager: routineManager)
                case .connectors:
                    ConnectorsTabView(mcpConnectorManager: mcpConnectorManager)
                case .memory:
                    MemoryTabView(memoryStore: memoryStore, settings: settings)
                case .settings:
                    ClickySettingsView(settings: settings, companionManager: companionManager)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sidebarSelection: Binding<ClickyHomeTab?> {
        Binding(
            get: { navigationState.selectedTab },
            set: { newSelection in
                if let newSelection {
                    navigationState.selectedTab = newSelection
                }
            }
        )
    }
}

// MARK: - Shared Bits

struct HomeTabHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title2.weight(.semibold))
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Renders Markdown with line breaks preserved (SwiftUI's Text handles inline styling).
struct MarkdownTextView: View {
    let markdownText: String

    var body: some View {
        Text(renderedText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var renderedText: AttributedString {
        let parsingOptions = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdownText, options: parsingOptions)) ?? AttributedString(markdownText)
    }
}

// MARK: - Chat

private struct ChatTabView: View {
    @ObservedObject var companionManager: CompanionManager
    @ObservedObject var settings: ClickySettings

    @State private var draftMessage: String = ""
    @State private var attachedFileURLs: [URL] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HomeTabHeader(
                    title: "Chat",
                    subtitle: "Hold \(settings.hotkeyConfiguration.pushToTalkChord.displayText) to talk · \(settings.hotkeyConfiguration.textInputTrigger.displayText) to type anywhere · \(settings.hotkeyConfiguration.dictationChord.displayText) to dictate · esc to stop"
                )
                Button("Clear") {
                    companionManager.clearChatTranscript()
                }
                .disabled(companionManager.chatTranscriptEntries.isEmpty)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)

            Divider()

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if companionManager.chatTranscriptEntries.isEmpty && companionManager.streamingResponseText.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Ask anything about what's on your screen.")
                                    .font(.headline)
                                Text("Try: \"walk me through exporting this video\", \"agent, find me three good espresso machines under $500\", \"every weekday at 9 summarize the top tech news\", or select some text and say \"make this shorter\".")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 30)
                        }

                        ForEach(companionManager.chatTranscriptEntries) { transcriptEntry in
                            ChatBubbleView(transcriptEntry: transcriptEntry)
                                .id(transcriptEntry.id)
                        }

                        if !companionManager.streamingResponseText.isEmpty {
                            ChatBubbleView(transcriptEntry: ChatTranscriptEntry(role: .assistant, text: companionManager.streamingResponseText, timestamp: Date()))
                                .opacity(0.7)
                                .id("streaming-response")
                        }
                    }
                    .padding(20)
                }
                .onChange(of: companionManager.chatTranscriptEntries.count) { _ in
                    if let lastEntry = companionManager.chatTranscriptEntries.last {
                        withAnimation {
                            scrollProxy.scrollTo(lastEntry.id, anchor: .bottom)
                        }
                    }
                }
            }

            if let lastErrorMessage = companionManager.lastErrorMessage {
                Text(lastErrorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if !attachedFileURLs.isEmpty {
                    HStack {
                        ForEach(attachedFileURLs, id: \.self) { attachedFileURL in
                            Label(attachedFileURL.lastPathComponent, systemImage: "doc")
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }
                        Button("Remove files") {
                            attachedFileURLs.removeAll()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    Button {
                        chooseFilesToAttach()
                    } label: {
                        Image(systemName: "paperclip")
                    }
                    .help("Attach files (PDFs, documents, images, code)")

                    TextField("Message Clicky… (return to send)", text: $draftMessage, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...6)
                        .onSubmit(sendDraftMessage)

                    Button("Send", action: sendDraftMessage)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .disabled(draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachedFileURLs.isEmpty)
                }
            }
            .padding(16)
        }
    }

    private func sendDraftMessage() {
        let messageToSend = draftMessage
        let filesToSend = attachedFileURLs
        guard !messageToSend.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !filesToSend.isEmpty else { return }
        draftMessage = ""
        attachedFileURLs = []
        companionManager.submitTypedQuestion(messageToSend, attachedFileURLs: filesToSend)
    }

    private func chooseFilesToAttach() {
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseDirectories = false
        if openPanel.runModal() == .OK {
            attachedFileURLs.append(contentsOf: openPanel.urls)
        }
    }
}

private struct ChatBubbleView: View {
    let transcriptEntry: ChatTranscriptEntry

    var body: some View {
        HStack {
            if transcriptEntry.role == .user {
                Spacer(minLength: 80)
            }
            Group {
                if transcriptEntry.role == .notice {
                    Label(transcriptEntry.text, systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    MarkdownTextView(markdownText: transcriptEntry.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(transcriptEntry.role == .user ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12))
                        )
                }
            }
            if transcriptEntry.role != .user {
                Spacer(minLength: 80)
            }
        }
    }
}

// MARK: - Agents

private struct AgentsTabView: View {
    @ObservedObject var agentManager: AgentManager
    @ObservedObject var companionManager: CompanionManager

    @State private var selectedJobIdentifier: UUID?
    @State private var newTaskDescription: String = ""
    @State private var isNewTaskComputerControl = false

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HomeTabHeader(title: "Agents", subtitle: "Background workers for research, writing and building. Say \"agent, …\" or ask Clicky to delegate.")

                VStack(alignment: .leading, spacing: 6) {
                    TextField("New task, e.g. compare the three best budget mechanical keyboards", text: $newTaskDescription, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                    HStack {
                        Toggle("Use my mouse & keyboard (Drive)", isOn: $isNewTaskComputerControl)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                        Spacer()
                        Button("Start") {
                            companionManager.startAgentFromHomeWindow(
                                taskDescription: newTaskDescription,
                                kind: isNewTaskComputerControl ? .drive : .agent
                            )
                            newTaskDescription = ""
                            selectedJobIdentifier = agentManager.jobs.first?.id
                        }
                        .disabled(newTaskDescription.trimmingCharacters(in: .whitespacesAndNewlines).count < 4)
                    }
                }

                List(agentManager.jobs, selection: $selectedJobIdentifier) { agentJob in
                    AgentJobRowView(agentJob: agentJob)
                        .tag(agentJob.id)
                }
                .listStyle(.inset)

                HStack {
                    Text("\(agentManager.activeJobCount) running")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear finished") {
                        agentManager.clearFinishedJobs()
                    }
                    .font(.caption)
                }
            }
            .padding(16)
            .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)

            Group {
                if let selectedJobIdentifier, let selectedJob = agentManager.job(withIdentifier: selectedJobIdentifier) {
                    AgentJobDetailView(agentJob: selectedJob, agentManager: agentManager)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("Select an agent to see its progress and report.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if selectedJobIdentifier == nil {
                selectedJobIdentifier = agentManager.jobs.first?.id
            }
        }
    }
}

private struct AgentStatusBadge: View {
    let status: AgentJobStatus

    var body: some View {
        Text(status.displayName)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(badgeColor.opacity(0.2)))
            .foregroundStyle(badgeColor)
    }

    private var badgeColor: Color {
        switch status {
        case .queued: return .gray
        case .running: return .blue
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }
}

private struct AgentJobRowView: View {
    let agentJob: AgentJob

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Image(systemName: agentJob.kind == .drive ? "cursorarrow.rays" : "sparkles")
                    .foregroundStyle(.secondary)
                Text(agentJob.title)
                    .lineLimit(1)
                Spacer()
                AgentStatusBadge(status: agentJob.status)
            }
            Text(agentJob.createdAt.formatted(date: .abbreviated, time: .shortened) + " · " + agentJob.sourceDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

private struct AgentJobDetailView: View {
    let agentJob: AgentJob
    @ObservedObject var agentManager: AgentManager

    @State private var followUpMessage: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(agentJob.title)
                        .font(.title3.weight(.semibold))
                    AgentStatusBadge(status: agentJob.status)
                    Spacer()
                    if !agentJob.status.isFinished {
                        Button("Stop") {
                            agentManager.cancelJob(jobIdentifier: agentJob.id)
                        }
                    } else {
                        Button("Retry") {
                            agentManager.retryJob(jobIdentifier: agentJob.id)
                        }
                    }
                    Button {
                        agentManager.openWorkspaceFolder(jobIdentifier: agentJob.id)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .help("Open the agent's workspace folder")
                    Button(role: .destructive) {
                        agentManager.deleteJob(jobIdentifier: agentJob.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("Delete this agent")
                }
                Text(agentJob.taskDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorMessage = agentJob.errorMessage, agentJob.status != .succeeded {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(agentJob.status == .failed ? Color.red : Color.orange)
                    }

                    if let resultMarkdown = agentJob.resultMarkdown {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Report")
                                .font(.headline)
                            MarkdownTextView(markdownText: resultMarkdown)
                                .padding(12)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Activity")
                            .font(.headline)
                        ForEach(agentJob.logEntries) { logEntry in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: iconName(for: logEntry.kind))
                                    .foregroundStyle(iconColor(for: logEntry.kind))
                                    .frame(width: 16)
                                Text(logEntry.text)
                                    .font(logEntry.kind == .toolCall ? Font.system(.callout, design: .monospaced) : Font.callout)
                                    .textSelection(.enabled)
                                    .lineLimit(logEntry.kind == .toolResult ? 4 : nil)
                                Spacer()
                                Text(logEntry.timestamp.formatted(date: .omitted, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(16)
            }

            Divider()

            HStack {
                TextField("Follow up — e.g. \"now make it a one-page PDF\"", text: $followUpMessage)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendFollowUp)
                Button("Send", action: sendFollowUp)
                    .disabled(followUpMessage.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
    }

    private func sendFollowUp() {
        agentManager.sendFollowUp(jobIdentifier: agentJob.id, followUpMessage: followUpMessage)
        followUpMessage = ""
    }

    private func iconName(for logEntryKind: AgentLogEntry.Kind) -> String {
        switch logEntryKind {
        case .status: return "circle.fill"
        case .assistantText: return "text.bubble"
        case .toolCall: return "wrench.and.screwdriver"
        case .toolResult: return "arrow.turn.down.right"
        case .error: return "exclamationmark.triangle"
        case .userMessage: return "person"
        }
    }

    private func iconColor(for logEntryKind: AgentLogEntry.Kind) -> Color {
        switch logEntryKind {
        case .error: return .red
        case .userMessage: return .accentColor
        case .status: return .green
        default: return .secondary
        }
    }
}

// MARK: - Routines

private struct RoutinesTabView: View {
    @ObservedObject var routineManager: RoutineManager

    @State private var routineBeingEdited: ClickyRoutine?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                HomeTabHeader(
                    title: "Routines",
                    subtitle: "Tasks that run on a schedule while Clicky is open — each run starts an agent. You can also create them by voice: \"every weekday at 8:30, give me a summary of the top AI news\"."
                )
                Button {
                    routineBeingEdited = ClickyRoutine.makeNew(name: "", prompt: "", schedule: .makeDefault())
                } label: {
                    Label("New routine", systemImage: "plus")
                }
            }

            if routineManager.routines.isEmpty {
                Text("No routines yet.")
                    .foregroundStyle(.secondary)
                    .padding(.top, 20)
                Spacer()
            } else {
                List {
                    ForEach(routineManager.routines) { routine in
                        HStack(spacing: 12) {
                            Toggle("", isOn: Binding(
                                get: { routine.isEnabled },
                                set: { isEnabled in
                                    var updatedRoutine = routine
                                    updatedRoutine.isEnabled = isEnabled
                                    if isEnabled {
                                        updatedRoutine.consecutiveFailureCount = 0
                                    }
                                    routineManager.updateRoutine(updatedRoutine)
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(routine.name.isEmpty ? "Untitled routine" : routine.name)
                                    .font(.headline)
                                Text(routine.schedule.humanReadableDescription
                                     + (routine.nextRunAt.map { " · next \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let lastRunSummary = routine.lastRunSummary {
                                    Text("Last run: \(lastRunSummary)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Run now") {
                                routineManager.runRoutineNow(routineIdentifier: routine.id)
                            }
                            Button("Edit") {
                                routineBeingEdited = routine
                            }
                            Button(role: .destructive) {
                                routineManager.deleteRoutine(routineIdentifier: routine.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.inset)
            }
        }
        .padding(20)
        .sheet(item: $routineBeingEdited) { editableRoutine in
            RoutineEditorView(
                initialRoutine: editableRoutine,
                isNewRoutine: !routineManager.routines.contains { $0.id == editableRoutine.id },
                onSave: { savedRoutine in
                    if routineManager.routines.contains(where: { $0.id == savedRoutine.id }) {
                        routineManager.updateRoutine(savedRoutine)
                    } else {
                        routineManager.addRoutine(ClickyRoutine.makeNew(name: savedRoutine.name, prompt: savedRoutine.prompt, schedule: savedRoutine.schedule))
                    }
                    routineBeingEdited = nil
                },
                onCancel: {
                    routineBeingEdited = nil
                }
            )
        }
    }
}

private struct RoutineEditorView: View {
    let initialRoutine: ClickyRoutine
    let isNewRoutine: Bool
    let onSave: (ClickyRoutine) -> Void
    let onCancel: () -> Void

    @State private var editedRoutine: ClickyRoutine
    @State private var timeOfDay: Date

    init(initialRoutine: ClickyRoutine, isNewRoutine: Bool, onSave: @escaping (ClickyRoutine) -> Void, onCancel: @escaping () -> Void) {
        self.initialRoutine = initialRoutine
        self.isNewRoutine = isNewRoutine
        self.onSave = onSave
        self.onCancel = onCancel
        _editedRoutine = State(initialValue: initialRoutine)
        let initialTimeOfDay = Calendar.current.date(
            bySettingHour: initialRoutine.schedule.hour,
            minute: initialRoutine.schedule.minute,
            second: 0,
            of: Date()
        ) ?? Date()
        _timeOfDay = State(initialValue: initialTimeOfDay)
    }

    private let weekdayLabels = ["S", "M", "T", "W", "T", "F", "S"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNewRoutine ? "New routine" : "Edit routine")
                .font(.title3.weight(.semibold))

            TextField("Name", text: $editedRoutine.name)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 4) {
                Text("What should the agent do each time?")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $editedRoutine.prompt)
                    .font(.body)
                    .frame(minHeight: 90)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            }

            Picker("Repeat", selection: $editedRoutine.schedule.kind) {
                ForEach(RoutineSchedule.Kind.allCases) { scheduleKind in
                    Text(scheduleKind.displayName).tag(scheduleKind)
                }
            }

            switch editedRoutine.schedule.kind {
            case .daily, .weekdays:
                DatePicker("At", selection: $timeOfDay, displayedComponents: .hourAndMinute)
            case .weekly:
                DatePicker("At", selection: $timeOfDay, displayedComponents: .hourAndMinute)
                HStack {
                    Text("On")
                    ForEach(1...7, id: \.self) { weekdayNumber in
                        let isWeekdaySelected = editedRoutine.schedule.weekdays.contains(weekdayNumber)
                        Button(weekdayLabels[weekdayNumber - 1]) {
                            if isWeekdaySelected {
                                editedRoutine.schedule.weekdays.removeAll { $0 == weekdayNumber }
                            } else {
                                editedRoutine.schedule.weekdays.append(weekdayNumber)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(isWeekdaySelected ? Color.accentColor : Color.gray)
                    }
                }
            case .everyNHours:
                Stepper("Every \(editedRoutine.schedule.intervalHours) hours", value: $editedRoutine.schedule.intervalHours, in: 1...48)
            case .once:
                DatePicker("When", selection: Binding(
                    get: { editedRoutine.schedule.onceDate ?? Date().addingTimeInterval(3600) },
                    set: { editedRoutine.schedule.onceDate = $0 }
                ))
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    var routineToSave = editedRoutine
                    let timeComponents = Calendar.current.dateComponents([.hour, .minute], from: timeOfDay)
                    routineToSave.schedule.hour = timeComponents.hour ?? 9
                    routineToSave.schedule.minute = timeComponents.minute ?? 0
                    if routineToSave.schedule.kind == .once && routineToSave.schedule.onceDate == nil {
                        routineToSave.schedule.onceDate = Date().addingTimeInterval(3600)
                    }
                    if routineToSave.name.trimmingCharacters(in: .whitespaces).isEmpty {
                        routineToSave.name = AgentManager.makeShortTitle(from: routineToSave.prompt)
                    }
                    onSave(routineToSave)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(editedRoutine.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

// MARK: - Connectors

private struct ConnectorsTabView: View {
    @ObservedObject var mcpConnectorManager: MCPConnectorManager

    @State private var connectorBeingEdited: MCPServerConfiguration?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                HomeTabHeader(
                    title: "Connectors",
                    subtitle: "Connect your apps to Clicky's agents with MCP servers — a local command (like an npx package) or a remote URL with an API token."
                )
                Button {
                    connectorBeingEdited = MCPServerConfiguration.makeEmpty()
                } label: {
                    Label("Add connector", systemImage: "plus")
                }
            }

            if mcpConnectorManager.serverConfigurations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No connectors yet. Some examples:")
                        .foregroundStyle(.secondary)
                    Text("• Files: `npx -y @modelcontextprotocol/server-filesystem ~/Documents`")
                    Text("• Web pages: `uvx mcp-server-fetch`")
                    Text("• GitHub, Linear, Notion, Slack and more publish MCP servers — paste their command or URL.")
                }
                .font(.callout)
                .padding(.top, 10)
                Spacer()
            } else {
                List {
                    ForEach(mcpConnectorManager.serverConfigurations) { serverConfiguration in
                        HStack(spacing: 12) {
                            Image(systemName: serverConfiguration.transportKind == .localCommand ? "terminal" : "globe")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(serverConfiguration.name)
                                    .font(.headline)
                                Text(serverConfiguration.transportKind == .localCommand ? serverConfiguration.commandLine : serverConfiguration.serverURL)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let statusText = mcpConnectorManager.statusTextByServerID[serverConfiguration.id] {
                                    Text(statusText)
                                        .font(.caption)
                                        .foregroundStyle(statusText.hasPrefix("Failed") ? Color.red : Color.green)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { serverConfiguration.isEnabled },
                                set: { isEnabled in
                                    var updatedConfiguration = serverConfiguration
                                    updatedConfiguration.isEnabled = isEnabled
                                    mcpConnectorManager.updateServer(updatedConfiguration)
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            Button("Test") {
                                Task { await mcpConnectorManager.testConnection(serverIdentifier: serverConfiguration.id) }
                            }
                            Button("Edit") {
                                connectorBeingEdited = serverConfiguration
                            }
                            Button(role: .destructive) {
                                mcpConnectorManager.removeServer(serverIdentifier: serverConfiguration.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.inset)
            }
        }
        .padding(20)
        .sheet(item: $connectorBeingEdited) { editableConfiguration in
            ConnectorEditorView(
                initialConfiguration: editableConfiguration,
                onSave: { savedConfiguration, bearerToken in
                    if mcpConnectorManager.serverConfigurations.contains(where: { $0.id == savedConfiguration.id }) {
                        mcpConnectorManager.updateServer(savedConfiguration)
                    } else {
                        mcpConnectorManager.addServer(savedConfiguration)
                    }
                    if let bearerToken {
                        KeychainStore.saveSecret(bearerToken, forAccount: savedConfiguration.bearerTokenKeychainAccount)
                    }
                    connectorBeingEdited = nil
                    Task { await mcpConnectorManager.testConnection(serverIdentifier: savedConfiguration.id) }
                },
                onCancel: {
                    connectorBeingEdited = nil
                }
            )
        }
    }
}

private struct ConnectorEditorView: View {
    let onSave: (MCPServerConfiguration, String?) -> Void
    let onCancel: () -> Void

    @State private var editedConfiguration: MCPServerConfiguration
    @State private var environmentVariablesText: String
    @State private var bearerTokenText: String = ""
    private let hasSavedBearerToken: Bool

    init(initialConfiguration: MCPServerConfiguration, onSave: @escaping (MCPServerConfiguration, String?) -> Void, onCancel: @escaping () -> Void) {
        self.onSave = onSave
        self.onCancel = onCancel
        _editedConfiguration = State(initialValue: initialConfiguration)
        let environmentLines = initialConfiguration.environmentVariables
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        _environmentVariablesText = State(initialValue: environmentLines.joined(separator: "\n"))
        hasSavedBearerToken = KeychainStore.hasSecret(forAccount: initialConfiguration.bearerTokenKeychainAccount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connector")
                .font(.title3.weight(.semibold))

            TextField("Name (e.g. GitHub)", text: $editedConfiguration.name)
                .textFieldStyle(.roundedBorder)

            Picker("Type", selection: $editedConfiguration.transportKind) {
                ForEach(MCPTransportKind.allCases) { transportKind in
                    Text(transportKind.displayName).tag(transportKind)
                }
            }
            .pickerStyle(.segmented)

            if editedConfiguration.transportKind == .localCommand {
                TextField("Command, e.g. npx -y @modelcontextprotocol/server-filesystem ~/Documents", text: $editedConfiguration.commandLine)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                Text("Runs in your login shell, so npx, uvx and Homebrew tools work like in Terminal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Environment variables (one KEY=value per line, e.g. API tokens)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $environmentVariablesText)
                        .font(.body.monospaced())
                        .frame(height: 70)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                }
            } else {
                TextField("Server URL, e.g. https://example.com/mcp", text: $editedConfiguration.serverURL)
                    .textFieldStyle(.roundedBorder)
                SecureField(hasSavedBearerToken ? "Token saved — type to replace" : "API token (sent as a Bearer token, stored in Keychain)", text: $bearerTokenText)
                    .textFieldStyle(.roundedBorder)
                Text("Servers that require an OAuth sign-in in the browser aren't supported yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("Enabled for agents", isOn: $editedConfiguration.isEnabled)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save & test") {
                    var configurationToSave = editedConfiguration
                    var parsedEnvironmentVariables: [String: String] = [:]
                    for environmentLine in environmentVariablesText.components(separatedBy: .newlines) {
                        let lineParts = environmentLine.split(separator: "=", maxSplits: 1).map(String.init)
                        guard lineParts.count == 2 else { continue }
                        let variableName = lineParts[0].trimmingCharacters(in: .whitespaces)
                        guard !variableName.isEmpty else { continue }
                        parsedEnvironmentVariables[variableName] = lineParts[1].trimmingCharacters(in: .whitespaces)
                    }
                    configurationToSave.environmentVariables = parsedEnvironmentVariables
                    let trimmedBearerToken = bearerTokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(configurationToSave, trimmedBearerToken.isEmpty ? nil : trimmedBearerToken)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(editedConfiguration.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - Memory

private struct MemoryTabView: View {
    @ObservedObject var memoryStore: MemoryStore
    @ObservedObject var settings: ClickySettings

    @State private var editableProfileText: String = ""
    @State private var hasUnsavedProfileChanges = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                HomeTabHeader(
                    title: "Memory",
                    subtitle: "What Clicky remembers between sessions, kept as plain text on your Mac. Screenshots are never stored."
                )
                Toggle("Memory on", isOn: $settings.isMemoryEnabled)
                    .toggleStyle(.switch)
            }

            Text("Profile — lasting facts and preferences (edit freely)")
                .font(.headline)
            TextEditor(text: $editableProfileText)
                .font(.body)
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: editableProfileText) { _ in
                    hasUnsavedProfileChanges = editableProfileText != memoryStore.profileText
                }

            HStack {
                Button("Save profile") {
                    memoryStore.saveProfileText(editableProfileText)
                    hasUnsavedProfileChanges = false
                }
                .disabled(!hasUnsavedProfileChanges)
                Spacer()
                Button("Show in Finder") {
                    NSWorkspace.shared.open(memoryStore.memoryFolderURL)
                }
                Button("Forget everything", role: .destructive) {
                    memoryStore.clearAllMemory()
                    editableProfileText = ""
                    hasUnsavedProfileChanges = false
                }
            }

            Text("Recent activity — short text summaries used as context")
                .font(.headline)
            ScrollView {
                Text(memoryStore.volatileText.isEmpty ? "Nothing yet." : memoryStore.volatileText)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120)
        }
        .padding(20)
        .onAppear {
            memoryStore.reloadFromDisk()
            editableProfileText = memoryStore.profileText
        }
    }
}
