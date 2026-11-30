//
//  AgentManager.swift
//  leanring-buddy
//
//  Background agents: say "agent, research X" (or let Clicky delegate) and
//  a job runs in the background with tools — web search, reading pages,
//  files in its own workspace folder, shell commands (with permission) and
//  any MCP connectors the user added. "Drive" jobs instead get the mouse and
//  keyboard and operate the Mac directly, screenshot by screenshot.
//
//  Each job keeps a log, writes its final report to RESULT.md in its
//  workspace, and can be stopped, retried or continued with a follow-up.
//

import AppKit
import Combine
import Foundation
import UserNotifications

nonisolated enum AgentJobKind: String, Codable {
    /// Researches, writes and builds using tools, in the background.
    case agent
    /// Operates the computer's mouse and keyboard.
    case drive

    var displayName: String {
        switch self {
        case .agent: return "Agent"
        case .drive: return "Drive"
        }
    }
}

nonisolated enum AgentJobStatus: String, Codable {
    case queued
    case running
    case succeeded
    case failed
    case cancelled

    var isFinished: Bool {
        self == .succeeded || self == .failed || self == .cancelled
    }

    var displayName: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Working"
        case .succeeded: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        }
    }
}

nonisolated struct AgentLogEntry: Codable, Identifiable, Equatable {
    nonisolated enum Kind: String, Codable {
        case status
        case assistantText
        case toolCall
        case toolResult
        case error
        case userMessage
    }

    var id: UUID
    var timestamp: Date
    var kind: Kind
    var text: String
}

nonisolated struct AgentJob: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var taskDescription: String
    var kind: AgentJobKind
    var status: AgentJobStatus
    var createdAt: Date
    var startedAt: Date?
    var finishedAt: Date?
    var logEntries: [AgentLogEntry]
    var resultMarkdown: String?
    var errorMessage: String?
    var workspaceFolderPath: String
    var sourceDescription: String
    var routineIdentifier: UUID?
}

@MainActor
final class AgentManager: ObservableObject {
    @Published private(set) var jobs: [AgentJob] = []

    let mcpConnectorManager: MCPConnectorManager

    /// Called once when any job finishes, so Clicky can announce it.
    var onJobFinished: ((AgentJob) -> Void)?
    /// Provided by CompanionManager: captures every display for drive jobs.
    var captureScreensForDrive: (() async throws -> [CompanionScreenCapture])?
    /// Provided by CompanionManager: flies the buddy to where a drive job is about to click.
    var showDriveTarget: ((CGPoint, CGRect, String?) -> Void)?

    private var runningTasksByJobID: [UUID: Task<Void, Never>] = [:]
    private var conversationsByJobID: [UUID: [AIConversationMessage]] = [:]
    private var contextImagesByJobID: [UUID: [AIImageAttachment]] = [:]
    private var finishWaitersByJobID: [UUID: [CheckedContinuation<AgentJob, Never>]] = [:]
    private let storageFileURL = ClickyStoragePaths.fileURL(named: "agents.json")

    private static let maximumWallClockSecondsPerRun: TimeInterval = 25 * 60
    private static let maximumStoredJobs = 200

    init(mcpConnectorManager: MCPConnectorManager) {
        self.mcpConnectorManager = mcpConnectorManager
        loadJobs()
    }

    private var hasRequestedNotificationPermission = false

    /// Asked the first time an agent starts rather than at launch, so the
    /// prompt shows up when it makes sense.
    private func requestNotificationPermissionIfNeeded() {
        guard !hasRequestedNotificationPermission else { return }
        hasRequestedNotificationPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    var activeJobCount: Int {
        jobs.filter { $0.status == .running || $0.status == .queued }.count
    }

    func job(withIdentifier jobIdentifier: UUID) -> AgentJob? {
        jobs.first(where: { $0.id == jobIdentifier })
    }

    // MARK: - Starting and Controlling Jobs

    @discardableResult
    func startJob(
        taskDescription: String,
        kind: AgentJobKind,
        contextImages: [AIImageAttachment] = [],
        sourceDescription: String,
        routineIdentifier: UUID? = nil
    ) -> AgentJob {
        let trimmedTaskDescription = taskDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let creationDate = Date()
        let jobIdentifier = UUID()

        let folderDateFormatter = DateFormatter()
        folderDateFormatter.dateFormat = "yyyy-MM-dd HHmm"
        let jobTitle = Self.makeShortTitle(from: trimmedTaskDescription)
        let workspaceFolderName = "\(folderDateFormatter.string(from: creationDate)) \(Self.makeFolderSafeName(from: jobTitle))"
        let workspaceFolderPath = (ClickySettings.shared.agentWorkspaceFolderPath as NSString).appendingPathComponent(workspaceFolderName)

        let newJob = AgentJob(
            id: jobIdentifier,
            title: jobTitle,
            taskDescription: trimmedTaskDescription,
            kind: kind,
            status: .queued,
            createdAt: creationDate,
            startedAt: nil,
            finishedAt: nil,
            logEntries: [AgentLogEntry(id: UUID(), timestamp: creationDate, kind: .status, text: "Queued from \(sourceDescription)")],
            resultMarkdown: nil,
            errorMessage: nil,
            workspaceFolderPath: workspaceFolderPath,
            sourceDescription: sourceDescription,
            routineIdentifier: routineIdentifier
        )

        requestNotificationPermissionIfNeeded()
        jobs.insert(newJob, at: 0)
        if !contextImages.isEmpty {
            contextImagesByJobID[jobIdentifier] = contextImages
        }
        saveJobs()
        startQueuedJobsIfPossible()
        return newJob
    }

    /// Suspends until the job finishes. Used by routines to record success.
    func waitForJobToFinish(jobIdentifier: UUID) async -> AgentJob? {
        guard let currentJob = job(withIdentifier: jobIdentifier) else { return nil }
        if currentJob.status.isFinished {
            return currentJob
        }
        return await withCheckedContinuation { continuation in
            finishWaitersByJobID[jobIdentifier, default: []].append(continuation)
        }
    }

    func cancelJob(jobIdentifier: UUID) {
        runningTasksByJobID[jobIdentifier]?.cancel()
        runningTasksByJobID[jobIdentifier] = nil
        finishJob(jobIdentifier: jobIdentifier, status: .cancelled, resultMarkdown: nil, errorMessage: "Stopped by you.")
        startQueuedJobsIfPossible()
    }

    /// Escape, or the user grabbing the mouse, stops every computer-control job.
    func cancelAllDriveJobs(reason: String) {
        for driveJob in jobs where driveJob.kind == .drive && !driveJob.status.isFinished {
            runningTasksByJobID[driveJob.id]?.cancel()
            runningTasksByJobID[driveJob.id] = nil
            finishJob(jobIdentifier: driveJob.id, status: .cancelled, resultMarkdown: nil, errorMessage: reason)
        }
    }

    var hasActiveDriveJob: Bool {
        jobs.contains { $0.kind == .drive && !$0.status.isFinished }
    }

    func retryJob(jobIdentifier: UUID) {
        guard let jobIndex = jobs.firstIndex(where: { $0.id == jobIdentifier }) else { return }
        runningTasksByJobID[jobIdentifier]?.cancel()
        runningTasksByJobID[jobIdentifier] = nil
        conversationsByJobID[jobIdentifier] = nil
        jobs[jobIndex].status = .queued
        jobs[jobIndex].finishedAt = nil
        jobs[jobIndex].errorMessage = nil
        jobs[jobIndex].resultMarkdown = nil
        appendLog(jobIdentifier: jobIdentifier, kind: .status, text: "Retrying from the start")
        saveJobs()
        startQueuedJobsIfPossible()
    }

    /// Continues a job with a new instruction, keeping what it already did.
    func sendFollowUp(jobIdentifier: UUID, followUpMessage: String) {
        let trimmedFollowUpMessage = followUpMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFollowUpMessage.isEmpty,
              let jobIndex = jobs.firstIndex(where: { $0.id == jobIdentifier }) else {
            return
        }

        runningTasksByJobID[jobIdentifier]?.cancel()
        runningTasksByJobID[jobIdentifier] = nil

        if var existingConversation = conversationsByJobID[jobIdentifier] {
            // A cancelled run may have ended on an assistant turn whose tool calls
            // never got results; providers reject that, so answer them first.
            if case .assistant(let lastAssistantTurn) = existingConversation.last, !lastAssistantTurn.toolCalls.isEmpty {
                existingConversation.append(.toolResults(lastAssistantTurn.toolCalls.map { toolCall in
                    AIToolResult(toolCallID: toolCall.id, toolName: toolCall.name, resultText: "Interrupted by the user.", isError: true)
                }))
            }
            existingConversation.append(.userText("Follow-up from the user: \(trimmedFollowUpMessage)"))
            conversationsByJobID[jobIdentifier] = existingConversation
        } else {
            // After an app restart the detailed history is gone; resume from the report.
            let previousReport = jobs[jobIndex].resultMarkdown ?? "(no report was written)"
            conversationsByJobID[jobIdentifier] = [
                .userText("""
                Original task: \(jobs[jobIndex].taskDescription)

                Your previous report:
                \(previousReport)

                Follow-up from the user: \(trimmedFollowUpMessage)
                """)
            ]
        }

        jobs[jobIndex].status = .queued
        jobs[jobIndex].finishedAt = nil
        jobs[jobIndex].errorMessage = nil
        appendLog(jobIdentifier: jobIdentifier, kind: .userMessage, text: trimmedFollowUpMessage)
        saveJobs()
        startQueuedJobsIfPossible()
    }

    func deleteJob(jobIdentifier: UUID) {
        runningTasksByJobID[jobIdentifier]?.cancel()
        runningTasksByJobID[jobIdentifier] = nil
        conversationsByJobID[jobIdentifier] = nil
        contextImagesByJobID[jobIdentifier] = nil
        jobs.removeAll { $0.id == jobIdentifier }
        saveJobs()
        startQueuedJobsIfPossible()
    }

    func clearFinishedJobs() {
        let finishedJobIdentifiers = jobs.filter { $0.status.isFinished }.map(\.id)
        for finishedJobIdentifier in finishedJobIdentifiers {
            conversationsByJobID[finishedJobIdentifier] = nil
            contextImagesByJobID[finishedJobIdentifier] = nil
        }
        jobs.removeAll { $0.status.isFinished }
        saveJobs()
    }

    func openWorkspaceFolder(jobIdentifier: UUID) {
        guard let targetJob = job(withIdentifier: jobIdentifier) else { return }
        let workspaceFolderURL = URL(fileURLWithPath: targetJob.workspaceFolderPath)
        try? FileManager.default.createDirectory(at: workspaceFolderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(workspaceFolderURL)
    }

    private func startQueuedJobsIfPossible() {
        let maximumConcurrentJobs = max(1, ClickySettings.shared.maximumConcurrentAgents)
        let queuedJobsOldestFirst = jobs.filter { $0.status == .queued }.reversed()

        for queuedJob in queuedJobsOldestFirst {
            guard runningTasksByJobID.count < maximumConcurrentJobs else { break }
            // Only one job may use the mouse and keyboard at a time.
            if queuedJob.kind == .drive {
                let anotherDriveJobIsRunning = jobs.contains { $0.kind == .drive && $0.status == .running && $0.id != queuedJob.id }
                if anotherDriveJobIsRunning { continue }
            }

            let queuedJobIdentifier = queuedJob.id
            updateJob(jobIdentifier: queuedJobIdentifier) { mutableJob in
                mutableJob.status = .running
                mutableJob.startedAt = mutableJob.startedAt ?? Date()
            }
            runningTasksByJobID[queuedJobIdentifier] = Task { [weak self] in
                await self?.runJob(jobIdentifier: queuedJobIdentifier)
            }
        }
    }

    // MARK: - The Agent Loop

    private func runJob(jobIdentifier: UUID) async {
        guard let runningJob = job(withIdentifier: jobIdentifier) else { return }
        let runStartDate = Date()
        appendLog(jobIdentifier: jobIdentifier, kind: .status, text: "Started")

        do {
            let agentEndpointConfiguration = try ClickySettings.shared.makeAgentEndpointConfiguration()
            let chatClient = AIChatClient(endpointConfiguration: agentEndpointConfiguration)
            let workspaceFolderURL = URL(fileURLWithPath: runningJob.workspaceFolderPath, isDirectory: true)
            try FileManager.default.createDirectory(at: workspaceFolderURL, withIntermediateDirectories: true)

            if runningJob.kind == .drive {
                let settings = ClickySettings.shared
                let isComputerControlApproved = UserApprovalPrompt.isActionApproved(
                    policy: settings.computerControlApprovalPolicy,
                    title: "Let Clicky use your mouse and keyboard?",
                    detail: "Clicky wants to operate your computer to: \(runningJob.taskDescription)\n\nMove your mouse or press Esc at any time to take back control.",
                    persistAlwaysAllow: { settings.computerControlPolicy = ToolApprovalPolicy.alwaysAllow.rawValue }
                )
                guard isComputerControlApproved else {
                    finishJob(jobIdentifier: jobIdentifier, status: .cancelled, resultMarkdown: nil, errorMessage: "Computer control wasn't allowed.")
                    return
                }
            }

            let mcpToolBindings = runningJob.kind == .agent ? await mcpConnectorManager.loadToolBindingsForEnabledServers() : []
            let toolbox = AgentToolbox(
                jobKind: runningJob.kind,
                workspaceFolderURL: workspaceFolderURL,
                mcpToolBindings: mcpToolBindings,
                mcpConnectorManager: mcpConnectorManager,
                captureScreens: captureScreensForDrive,
                showDriveTarget: showDriveTarget
            )

            var conversation = conversationsByJobID[jobIdentifier] ?? [makeInitialUserMessage(for: runningJob)]
            let systemPrompt = makeSystemPrompt(for: runningJob, workspaceFolderURL: workspaceFolderURL, toolbox: toolbox)
            let maximumIterations = runningJob.kind == .drive ? 60 : 40

            for _ in 1...maximumIterations {
                try Task.checkCancellation()
                if Date().timeIntervalSince(runStartDate) > Self.maximumWallClockSecondsPerRun {
                    throw MCPClientError(message: "Stopped after 25 minutes without finishing. Retry it, or send a follow-up to continue.")
                }

                let chatResult = try await chatClient.streamChat(AIChatRequest(
                    systemPrompt: systemPrompt,
                    messages: conversation,
                    tools: toolbox.toolDefinitions,
                    maxOutputTokens: 16_000
                ))
                try Task.checkCancellation()

                let assistantTurn = chatResult.assistantTurn
                conversation.append(.assistant(assistantTurn))
                conversationsByJobID[jobIdentifier] = conversation

                let trimmedAssistantText = assistantTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)

                if assistantTurn.toolCalls.isEmpty {
                    let finalReport = trimmedAssistantText.isEmpty ? "The agent finished without writing a report." : trimmedAssistantText
                    try? finalReport.write(to: workspaceFolderURL.appendingPathComponent("RESULT.md"), atomically: true, encoding: .utf8)
                    finishJob(jobIdentifier: jobIdentifier, status: .succeeded, resultMarkdown: finalReport, errorMessage: nil)
                    return
                }

                if !trimmedAssistantText.isEmpty {
                    appendLog(jobIdentifier: jobIdentifier, kind: .assistantText, text: trimmedAssistantText)
                }

                var toolResults: [AIToolResult] = []
                for toolCall in assistantTurn.toolCalls {
                    try Task.checkCancellation()
                    appendLog(jobIdentifier: jobIdentifier, kind: .toolCall, text: toolbox.describeToolCall(toolCall))
                    let toolResult = await toolbox.executeToolCall(toolCall)
                    let resultPreview = String(toolResult.resultText.prefix(400))
                    let imageNote = toolResult.resultImages.isEmpty ? "" : " [+\(toolResult.resultImages.count) screenshot(s)]"
                    appendLog(
                        jobIdentifier: jobIdentifier,
                        kind: toolResult.isError ? .error : .toolResult,
                        text: resultPreview + imageNote
                    )
                    toolResults.append(toolResult)

                    if toolbox.didUserTakeBackControl {
                        break
                    }
                }

                // Every tool call needs a result, even ones skipped after the user took over.
                let answeredToolCallIdentifiers = Set(toolResults.map(\.toolCallID))
                for unansweredToolCall in assistantTurn.toolCalls where !answeredToolCallIdentifiers.contains(unansweredToolCall.id) {
                    toolResults.append(AIToolResult(toolCallID: unansweredToolCall.id, toolName: unansweredToolCall.name, resultText: "Skipped: the user took back control.", isError: true))
                }

                conversation.append(.toolResults(toolResults))
                conversation = Self.removingOlderScreenshots(from: conversation, keepingMostRecent: 3)
                conversationsByJobID[jobIdentifier] = conversation

                if toolbox.didUserTakeBackControl {
                    finishJob(jobIdentifier: jobIdentifier, status: .cancelled, resultMarkdown: nil, errorMessage: "You moved the mouse, so Clicky handed control back to you. Send a follow-up to continue.")
                    return
                }
            }

            finishJob(
                jobIdentifier: jobIdentifier,
                status: .failed,
                resultMarkdown: nil,
                errorMessage: "Stopped after \(maximumIterations) steps without finishing. Send a follow-up to keep going."
            )
        } catch is CancellationError {
            finishJob(jobIdentifier: jobIdentifier, status: .cancelled, resultMarkdown: nil, errorMessage: "Stopped.")
        } catch {
            if Task.isCancelled {
                finishJob(jobIdentifier: jobIdentifier, status: .cancelled, resultMarkdown: nil, errorMessage: "Stopped.")
            } else {
                finishJob(jobIdentifier: jobIdentifier, status: .failed, resultMarkdown: nil, errorMessage: error.localizedDescription)
            }
        }
    }

    private func makeInitialUserMessage(for agentJob: AgentJob) -> AIConversationMessage {
        var contentParts: [AIContentPart] = [.text("Task: \(agentJob.taskDescription)")]
        let contextImages = contextImagesByJobID[agentJob.id] ?? []
        if !contextImages.isEmpty {
            contentParts.append(.text("Screenshots of the user's screen when they asked (for context):"))
            contentParts.append(contentsOf: contextImages.map { AIContentPart.image($0) })
        }
        return .user(contentParts)
    }

    private func makeSystemPrompt(for agentJob: AgentJob, workspaceFolderURL: URL, toolbox: AgentToolbox) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .full
        dateFormatter.timeStyle = .short

        var promptSections: [String] = []
        promptSections.append("""
        You are a Clicky agent: a capable assistant the user delegated a task to from their Mac. You work on your own, in the background, until the task is done.
        Today is \(dateFormatter.string(from: Date())). The user's time zone is \(TimeZone.current.identifier).
        Your workspace folder is \(workspaceFolderURL.path). Save anything you make there (relative paths go there automatically).
        """)

        switch agentJob.kind {
        case .agent:
            promptSections.append("""
            How to work:
            - Make a short plan, then act. Use tools freely, but prefer a few high-value calls over many tiny ones.
            - Research: search, open the best sources with fetch_url, cross-check facts, and keep track of URLs.
            - Writing and building: write real files into the workspace (documents as Markdown, code as source files). Run code with run_shell_command when it helps; the user may be asked to approve commands.
            - Use the user's connected apps (tools starting with mcp_) when the task involves them.
            - Don't ask the user questions mid-task. Make sensible assumptions and list them in your report.
            - Never send messages or emails, make purchases, or delete files unless the task explicitly asks for it.
            When you're finished, reply WITHOUT calling any tool. That final reply is your report, in Markdown: start with a one-sentence summary, then the details, then a "Files" section listing anything you saved and a "Sources" section with links you used.
            """)
        case .drive:
            promptSections.append("""
            You are operating the user's real Mac with their mouse and keyboard.
            - Start with take_screenshot. Coordinates are pixels in the screenshot you were given (origin top-left), on the screen number you name.
            - After each action you get a fresh screenshot; check it worked before moving on.
            - Prefer keyboard shortcuts and typing into fields over hunting for tiny buttons. Use open_url and open_application to get places fast.
            - Never type passwords, payment details, or other secrets, and never send messages, post, purchase, or delete anything unless the task explicitly says to. If you reach a sign-in or payment step, stop and explain.
            - If the user moves the mouse, you'll be stopped; that's expected.
            When the task is done (or you're blocked), reply WITHOUT calling any tool, with a short Markdown report of what you did and anything the user needs to do next.
            """)
        }

        if !toolbox.mcpToolBindings.isEmpty {
            let connectorNames = Set(toolbox.mcpToolBindings.map(\.serverName)).sorted().joined(separator: ", ")
            promptSections.append("Connected apps available through mcp_ tools: \(connectorNames).")
        }

        if let memorySection = MemoryStore.shared.makeSystemPromptSection() {
            promptSections.append(memorySection)
        }

        return promptSections.joined(separator: "\n\n")
    }

    /// Long drive sessions would otherwise send dozens of old screenshots on
    /// every step. Keep the latest few and replace older ones with a note.
    static func removingOlderScreenshots(from conversation: [AIConversationMessage], keepingMostRecent numberOfScreenshotsToKeep: Int) -> [AIConversationMessage] {
        var remainingScreenshotsToKeep = numberOfScreenshotsToKeep
        var prunedConversationReversed: [AIConversationMessage] = []

        for conversationMessage in conversation.reversed() {
            guard case .toolResults(let toolResults) = conversationMessage else {
                prunedConversationReversed.append(conversationMessage)
                continue
            }
            let prunedToolResults = toolResults.map { toolResult -> AIToolResult in
                guard !toolResult.resultImages.isEmpty else { return toolResult }
                if remainingScreenshotsToKeep > 0 {
                    remainingScreenshotsToKeep -= 1
                    return toolResult
                }
                return AIToolResult(
                    toolCallID: toolResult.toolCallID,
                    toolName: toolResult.toolName,
                    resultText: toolResult.resultText + "\n[older screenshot removed to save space]",
                    resultImages: [],
                    isError: toolResult.isError
                )
            }
            prunedConversationReversed.append(.toolResults(prunedToolResults))
        }

        return prunedConversationReversed.reversed()
    }

    // MARK: - State Updates

    private func updateJob(jobIdentifier: UUID, _ applyChanges: (inout AgentJob) -> Void) {
        guard let jobIndex = jobs.firstIndex(where: { $0.id == jobIdentifier }) else { return }
        applyChanges(&jobs[jobIndex])
    }

    private func appendLog(jobIdentifier: UUID, kind: AgentLogEntry.Kind, text: String) {
        updateJob(jobIdentifier: jobIdentifier) { mutableJob in
            mutableJob.logEntries.append(AgentLogEntry(id: UUID(), timestamp: Date(), kind: kind, text: text))
            if mutableJob.logEntries.count > 400 {
                mutableJob.logEntries.removeFirst(mutableJob.logEntries.count - 400)
            }
        }
    }

    private func finishJob(jobIdentifier: UUID, status: AgentJobStatus, resultMarkdown: String?, errorMessage: String?) {
        guard let jobIndex = jobs.firstIndex(where: { $0.id == jobIdentifier }),
              !jobs[jobIndex].status.isFinished else {
            return
        }

        jobs[jobIndex].status = status
        jobs[jobIndex].finishedAt = Date()
        if let resultMarkdown {
            jobs[jobIndex].resultMarkdown = resultMarkdown
        }
        jobs[jobIndex].errorMessage = errorMessage
        let finishedLogText: String
        switch status {
        case .succeeded: finishedLogText = "Finished"
        case .cancelled: finishedLogText = errorMessage ?? "Stopped"
        default: finishedLogText = "Failed: \(errorMessage ?? "unknown error")"
        }
        appendLog(jobIdentifier: jobIdentifier, kind: status == .failed ? .error : .status, text: finishedLogText)

        runningTasksByJobID[jobIdentifier] = nil
        saveJobs()

        let finishedJob = jobs[jobIndex]
        postCompletionNotification(for: finishedJob)
        onJobFinished?(finishedJob)

        for finishWaiter in finishWaitersByJobID[jobIdentifier] ?? [] {
            finishWaiter.resume(returning: finishedJob)
        }
        finishWaitersByJobID[jobIdentifier] = nil

        startQueuedJobsIfPossible()
    }

    private func postCompletionNotification(for finishedJob: AgentJob) {
        guard finishedJob.status != .cancelled else { return }
        let notificationContent = UNMutableNotificationContent()
        notificationContent.title = finishedJob.status == .succeeded ? "Agent finished: \(finishedJob.title)" : "Agent couldn't finish: \(finishedJob.title)"
        let firstReportLine = (finishedJob.resultMarkdown ?? finishedJob.errorMessage ?? "")
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        notificationContent.body = String(firstReportLine.replacingOccurrences(of: "#", with: "").prefix(180))
        notificationContent.sound = .default
        let notificationRequest = UNNotificationRequest(identifier: finishedJob.id.uuidString, content: notificationContent, trigger: nil)
        UNUserNotificationCenter.current().add(notificationRequest) { _ in }
    }

    // MARK: - Persistence

    private func loadJobs() {
        guard let storedData = try? Data(contentsOf: storageFileURL),
              let decodedJobs = try? ClickyStoragePaths.makeJSONDecoder().decode([AgentJob].self, from: storedData) else {
            return
        }
        // Jobs that were mid-run when Clicky quit can't resume their live state.
        jobs = decodedJobs.map { storedJob in
            var restoredJob = storedJob
            if !restoredJob.status.isFinished {
                restoredJob.status = .failed
                restoredJob.errorMessage = "Clicky was closed while this was running. Retry it or send a follow-up."
                restoredJob.finishedAt = Date()
            }
            return restoredJob
        }
    }

    private func saveJobs() {
        if jobs.count > Self.maximumStoredJobs {
            jobs = Array(jobs.prefix(Self.maximumStoredJobs))
        }
        guard let encodedData = try? ClickyStoragePaths.makeJSONEncoder().encode(jobs) else { return }
        try? encodedData.write(to: storageFileURL, options: .atomic)
    }

    // MARK: - Naming

    static func makeShortTitle(from taskDescription: String) -> String {
        let titleWords = taskDescription
            .replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ")
            .prefix(7)
            .joined(separator: " ")
        guard let firstCharacter = titleWords.first else { return "Untitled task" }
        let capitalizedTitle = firstCharacter.uppercased() + titleWords.dropFirst()
        return taskDescription.split(separator: " ").count > 7 ? capitalizedTitle + "…" : capitalizedTitle
    }

    static func makeFolderSafeName(from title: String) -> String {
        let forbiddenCharacters = CharacterSet(charactersIn: "/\\:?%*|\"<>…")
        let safeName = title.unicodeScalars.map { forbiddenCharacters.contains($0) ? " " : String($0) }.joined()
        return String(safeName.trimmingCharacters(in: .whitespaces).prefix(50))
    }
}

// MARK: - Tools

@MainActor
final class AgentToolbox {
    let jobKind: AgentJobKind
    let workspaceFolderURL: URL
    let mcpToolBindings: [MCPToolBinding]

    private let mcpConnectorManager: MCPConnectorManager
    private let captureScreens: (() async throws -> [CompanionScreenCapture])?
    private let showDriveTarget: ((CGPoint, CGRect, String?) -> Void)?
    private var latestScreenCaptures: [CompanionScreenCapture] = []
    /// Where the agent last left the pointer, to notice the user grabbing the mouse.
    private var pointerLocationLeftByAgent: CGPoint?
    private(set) var didUserTakeBackControl = false

    private static let sensitivePathFragments = ["/.ssh", "/.gnupg", "/.aws", "/Library/Keychains", "/Library/Cookies", "/.config/gcloud", "/Library/Application Support/Clicky"]

    init(
        jobKind: AgentJobKind,
        workspaceFolderURL: URL,
        mcpToolBindings: [MCPToolBinding],
        mcpConnectorManager: MCPConnectorManager,
        captureScreens: (() async throws -> [CompanionScreenCapture])?,
        showDriveTarget: ((CGPoint, CGRect, String?) -> Void)?
    ) {
        self.jobKind = jobKind
        self.workspaceFolderURL = workspaceFolderURL
        self.mcpToolBindings = mcpToolBindings
        self.mcpConnectorManager = mcpConnectorManager
        self.captureScreens = captureScreens
        self.showDriveTarget = showDriveTarget
    }

    // MARK: Definitions

    private static func objectSchema(_ properties: [String: [String: Any]], required requiredPropertyNames: [String] = []) -> [String: Any] {
        [
            "type": "object",
            "properties": properties,
            "required": requiredPropertyNames
        ]
    }

    private static let webTools: [AIToolDefinition] = [
        AIToolDefinition(
            name: "web_search",
            description: "Search the web. Returns titles, URLs and snippets.",
            inputSchema: objectSchema([
                "query": ["type": "string", "description": "What to search for"],
                "max_results": ["type": "integer", "description": "How many results (1-15, default 8)"]
            ], required: ["query"])
        ),
        AIToolDefinition(
            name: "fetch_url",
            description: "Download a web page and return its readable text.",
            inputSchema: objectSchema([
                "url": ["type": "string", "description": "The http(s) URL to read"]
            ], required: ["url"])
        )
    ]

    private static let fileAndShellTools: [AIToolDefinition] = [
        AIToolDefinition(
            name: "list_files",
            description: "List files in a folder. Relative paths are inside your workspace; absolute paths and ~ are allowed for reading.",
            inputSchema: objectSchema([
                "path": ["type": "string", "description": "Folder path (default: the workspace)"]
            ])
        ),
        AIToolDefinition(
            name: "read_file",
            description: "Read a file: text, code, PDF, Word/RTF documents, or an image.",
            inputSchema: objectSchema([
                "path": ["type": "string", "description": "File path (relative to the workspace, absolute, or starting with ~)"]
            ], required: ["path"])
        ),
        AIToolDefinition(
            name: "write_file",
            description: "Create or overwrite a text file inside your workspace folder.",
            inputSchema: objectSchema([
                "path": ["type": "string", "description": "Path relative to the workspace, e.g. report.md or site/index.html"],
                "content": ["type": "string", "description": "The full file contents"]
            ], required: ["path", "content"])
        ),
        AIToolDefinition(
            name: "run_shell_command",
            description: "Run a zsh command on the user's Mac with the workspace as the working directory. Use it to run code, install packages, convert files, or use command-line tools. The user may need to approve it.",
            inputSchema: objectSchema([
                "command": ["type": "string", "description": "The shell command"],
                "timeout_seconds": ["type": "integer", "description": "Maximum run time (default 120, max 600)"]
            ], required: ["command"])
        ),
        AIToolDefinition(
            name: "remember",
            description: "Save a durable fact or preference about the user to Clicky's memory (for example a preference they stated).",
            inputSchema: objectSchema([
                "fact": ["type": "string", "description": "One short sentence"]
            ], required: ["fact"])
        )
    ]

    private static let computerTools: [AIToolDefinition] = [
        AIToolDefinition(
            name: "take_screenshot",
            description: "Capture every screen. Returns images labeled with screen numbers and pixel dimensions.",
            inputSchema: objectSchema([:])
        ),
        AIToolDefinition(
            name: "click",
            description: "Click at a point in the latest screenshot's pixel coordinates.",
            inputSchema: objectSchema([
                "x": ["type": "number"],
                "y": ["type": "number"],
                "screen": ["type": "integer", "description": "Screen number from the screenshot label (default: the cursor's screen)"],
                "button": ["type": "string", "enum": ["left", "right"]],
                "double_click": ["type": "boolean"],
                "label": ["type": "string", "description": "Short name of what you're clicking"]
            ], required: ["x", "y"])
        ),
        AIToolDefinition(
            name: "type_text",
            description: "Type text into whatever has keyboard focus.",
            inputSchema: objectSchema([
                "text": ["type": "string"]
            ], required: ["text"])
        ),
        AIToolDefinition(
            name: "press_keys",
            description: "Press a key or shortcut, like \"enter\", \"tab\", \"cmd+l\", \"cmd+shift+t\", \"down\".",
            inputSchema: objectSchema([
                "keys": ["type": "string"]
            ], required: ["keys"])
        ),
        AIToolDefinition(
            name: "scroll",
            description: "Scroll at a point in screenshot coordinates.",
            inputSchema: objectSchema([
                "x": ["type": "number"],
                "y": ["type": "number"],
                "screen": ["type": "integer"],
                "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "amount": ["type": "integer", "description": "Lines to scroll (default 5)"]
            ], required: ["x", "y", "direction"])
        ),
        AIToolDefinition(
            name: "drag",
            description: "Drag from one point to another (screenshot coordinates, same screen).",
            inputSchema: objectSchema([
                "from_x": ["type": "number"],
                "from_y": ["type": "number"],
                "to_x": ["type": "number"],
                "to_y": ["type": "number"],
                "screen": ["type": "integer"]
            ], required: ["from_x", "from_y", "to_x", "to_y"])
        ),
        AIToolDefinition(
            name: "wait",
            description: "Wait for something to load, then take a screenshot.",
            inputSchema: objectSchema([
                "seconds": ["type": "number", "description": "1-10 seconds"]
            ], required: ["seconds"])
        ),
        AIToolDefinition(
            name: "open_url",
            description: "Open a URL in the user's default browser.",
            inputSchema: objectSchema([
                "url": ["type": "string"]
            ], required: ["url"])
        ),
        AIToolDefinition(
            name: "open_application",
            description: "Open (or switch to) an app by name, like \"Safari\" or \"Notes\".",
            inputSchema: objectSchema([
                "name": ["type": "string"]
            ], required: ["name"])
        )
    ]

    var toolDefinitions: [AIToolDefinition] {
        switch jobKind {
        case .agent:
            return Self.webTools + Self.fileAndShellTools + mcpToolBindings.map(\.aiToolDefinition)
        case .drive:
            return Self.computerTools + Self.webTools
        }
    }

    func describeToolCall(_ toolCall: AIToolCall) -> String {
        switch toolCall.name {
        case "web_search": return "Searching: \(toolCall.stringArgument("query") ?? "")"
        case "fetch_url": return "Reading \(toolCall.stringArgument("url") ?? "")"
        case "list_files": return "Listing \(toolCall.stringArgument("path") ?? "workspace")"
        case "read_file": return "Reading file \(toolCall.stringArgument("path") ?? "")"
        case "write_file": return "Writing \(toolCall.stringArgument("path") ?? "")"
        case "run_shell_command": return "$ \(toolCall.stringArgument("command") ?? "")"
        case "remember": return "Remembering: \(toolCall.stringArgument("fact") ?? "")"
        case "take_screenshot": return "Looking at the screen"
        case "click": return "Clicking \(toolCall.stringArgument("label") ?? "at \(Int(toolCall.numberArgument("x") ?? 0)),\(Int(toolCall.numberArgument("y") ?? 0))")"
        case "type_text": return "Typing \"\(String((toolCall.stringArgument("text") ?? "").prefix(60)))\""
        case "press_keys": return "Pressing \(toolCall.stringArgument("keys") ?? "")"
        case "scroll": return "Scrolling \(toolCall.stringArgument("direction") ?? "")"
        case "drag": return "Dragging"
        case "wait": return "Waiting \(toolCall.numberArgument("seconds") ?? 1)s"
        case "open_url": return "Opening \(toolCall.stringArgument("url") ?? "")"
        case "open_application": return "Opening \(toolCall.stringArgument("name") ?? "")"
        default:
            if let toolBinding = mcpToolBindings.first(where: { $0.exposedToolName == toolCall.name }) {
                return "Using \(toolBinding.serverName): \(toolBinding.originalToolName)"
            }
            return "Calling \(toolCall.name)"
        }
    }

    // MARK: Execution

    func executeToolCall(_ toolCall: AIToolCall) async -> AIToolResult {
        do {
            return try await performToolCall(toolCall)
        } catch {
            return AIToolResult(toolCallID: toolCall.id, toolName: toolCall.name, resultText: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func makeResult(_ toolCall: AIToolCall, _ resultText: String, images: [AIImageAttachment] = [], isError: Bool = false) -> AIToolResult {
        AIToolResult(toolCallID: toolCall.id, toolName: toolCall.name, resultText: resultText, resultImages: images, isError: isError)
    }

    private func performToolCall(_ toolCall: AIToolCall) async throws -> AIToolResult {
        switch toolCall.name {
        case "web_search":
            let searchQuery = toolCall.stringArgument("query") ?? ""
            let maximumResultCount = Int(toolCall.numberArgument("max_results") ?? 8)
            let braveSearchAPIKey = KeychainStore.readSecret(forAccount: KeychainAccounts.braveSearchAPIKey)
            let searchResults = try await AgentWebTools.searchWeb(query: searchQuery, maximumResultCount: maximumResultCount, braveSearchAPIKey: braveSearchAPIKey)
            return makeResult(toolCall, AgentWebTools.formatSearchResultsForModel(searchResults, query: searchQuery))

        case "fetch_url":
            let pageText = try await AgentWebTools.fetchReadableText(fromURLString: toolCall.stringArgument("url") ?? "", maximumCharacterCount: 24_000)
            return makeResult(toolCall, pageText)

        case "list_files":
            let folderURL = resolvePath(toolCall.stringArgument("path") ?? "")
            try ensurePathIsReadable(folderURL)
            let folderEntries = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])
            let listingLines = folderEntries.prefix(300).map { entryURL -> String in
                let resourceValues = try? entryURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if resourceValues?.isDirectory == true {
                    return entryURL.lastPathComponent + "/"
                }
                return "\(entryURL.lastPathComponent) (\((resourceValues?.fileSize ?? 0) / 1024) KB)"
            }
            return makeResult(toolCall, listingLines.isEmpty ? "(empty folder) \(folderURL.path)" : "\(folderURL.path):\n" + listingLines.sorted().joined(separator: "\n"))

        case "read_file":
            let fileURL = resolvePath(toolCall.stringArgument("path") ?? "")
            try ensurePathIsReadable(fileURL)
            switch AttachmentContentLoader.loadAttachment(from: fileURL, maximumTextCharacters: 40_000) {
            case .text(_, let fileContent):
                return makeResult(toolCall, fileContent)
            case .image(let fileName, let imageAttachment):
                return makeResult(toolCall, "Image \(fileName):", images: [imageAttachment])
            case .unsupported(let fileName, let reason):
                return makeResult(toolCall, "Couldn't read \(fileName): \(reason)", isError: true)
            }

        case "write_file":
            let fileURL = resolvePath(toolCall.stringArgument("path") ?? "untitled.md")
            guard fileURL.standardizedFileURL.path.hasPrefix(workspaceFolderURL.standardizedFileURL.path) else {
                return makeResult(toolCall, "You can only write inside your workspace folder (\(workspaceFolderURL.path)). Use a relative path.", isError: true)
            }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fileContent = toolCall.stringArgument("content") ?? ""
            try fileContent.write(to: fileURL, atomically: true, encoding: .utf8)
            return makeResult(toolCall, "Saved \(fileURL.path) (\(fileContent.count) characters).")

        case "run_shell_command":
            let shellCommand = toolCall.stringArgument("command") ?? ""
            let settings = ClickySettings.shared
            let isCommandApproved = UserApprovalPrompt.isActionApproved(
                policy: settings.agentShellCommandApprovalPolicy,
                title: "Let a Clicky agent run this command?",
                detail: "\(shellCommand)\n\nIt will run in: \(workspaceFolderURL.path)",
                persistAlwaysAllow: { settings.agentShellCommandPolicy = ToolApprovalPolicy.alwaysAllow.rawValue }
            )
            guard isCommandApproved else {
                return makeResult(toolCall, "The user didn't allow this command. Find another way, or explain what you would have run in your report.", isError: true)
            }
            let timeoutSeconds = min(max(toolCall.numberArgument("timeout_seconds") ?? 120, 5), 600)
            let commandOutcome = await ShellCommandRunner.run(command: shellCommand, workingDirectoryURL: workspaceFolderURL, timeoutSeconds: timeoutSeconds)
            return makeResult(toolCall, "exit code \(commandOutcome.exitCode)\(commandOutcome.didTimeOut ? " (timed out)" : "")\n\(commandOutcome.combinedOutput)", isError: commandOutcome.exitCode != 0)

        case "remember":
            let factToRemember = toolCall.stringArgument("fact") ?? ""
            MemoryStore.shared.rememberProfileFact(factToRemember)
            return makeResult(toolCall, "Saved to memory.")

        case "take_screenshot":
            return try await makeScreenshotResult(for: toolCall, leadingText: "Current screens:")

        case "click":
            if let interruptionResult = checkForUserTakeover(toolCall) { return interruptionResult }
            let (globalPoint, displayFrame) = try await resolveScreenshotPoint(x: toolCall.numberArgument("x"), y: toolCall.numberArgument("y"), screenNumber: toolCall.numberArgument("screen").map { Int($0) })
            showDriveTarget?(globalPoint, displayFrame, toolCall.stringArgument("label"))
            try await Task.sleep(nanoseconds: 350_000_000)
            let mouseButton: ComputerControlDriver.MouseButtonChoice = toolCall.stringArgument("button") == "right" ? .right : .left
            ComputerControlDriver.click(atAppKitGlobalPoint: globalPoint, mouseButton: mouseButton, clickCount: toolCall.boolArgument("double_click") == true ? 2 : 1)
            pointerLocationLeftByAgent = globalPoint
            return try await makeScreenshotResult(for: toolCall, leadingText: "Clicked. Screen now:", settleSeconds: 0.8)

        case "type_text":
            if let interruptionResult = checkForUserTakeover(toolCall) { return interruptionResult }
            let textToType = toolCall.stringArgument("text") ?? ""
            if textToType.count > 120 {
                await ComputerControlDriver.pasteTextIntoFocusedApp(textToType)
            } else {
                ComputerControlDriver.typeText(textToType)
            }
            return try await makeScreenshotResult(for: toolCall, leadingText: "Typed. Screen now:", settleSeconds: 0.5)

        case "press_keys":
            if let interruptionResult = checkForUserTakeover(toolCall) { return interruptionResult }
            let keyCombination = toolCall.stringArgument("keys") ?? ""
            guard ComputerControlDriver.pressKeyCombination(keyCombination) else {
                return makeResult(toolCall, "Unknown key combination \"\(keyCombination)\". Use names like enter, tab, escape, up, down, cmd+c.", isError: true)
            }
            return try await makeScreenshotResult(for: toolCall, leadingText: "Pressed \(keyCombination). Screen now:", settleSeconds: 0.7)

        case "scroll":
            if let interruptionResult = checkForUserTakeover(toolCall) { return interruptionResult }
            let (globalPoint, _) = try await resolveScreenshotPoint(x: toolCall.numberArgument("x"), y: toolCall.numberArgument("y"), screenNumber: toolCall.numberArgument("screen").map { Int($0) })
            let scrollAmount = Int(toolCall.numberArgument("amount") ?? 5)
            var horizontalDelta = 0
            var verticalDelta = 0
            switch toolCall.stringArgument("direction") ?? "down" {
            case "up": verticalDelta = scrollAmount
            case "left": horizontalDelta = scrollAmount
            case "right": horizontalDelta = -scrollAmount
            default: verticalDelta = -scrollAmount
            }
            ComputerControlDriver.scroll(atAppKitGlobalPoint: globalPoint, deltaX: horizontalDelta, deltaY: verticalDelta)
            pointerLocationLeftByAgent = globalPoint
            return try await makeScreenshotResult(for: toolCall, leadingText: "Scrolled. Screen now:", settleSeconds: 0.6)

        case "drag":
            if let interruptionResult = checkForUserTakeover(toolCall) { return interruptionResult }
            let screenNumber = toolCall.numberArgument("screen").map { Int($0) }
            let (startPoint, _) = try await resolveScreenshotPoint(x: toolCall.numberArgument("from_x"), y: toolCall.numberArgument("from_y"), screenNumber: screenNumber)
            let (endPoint, _) = try await resolveScreenshotPoint(x: toolCall.numberArgument("to_x"), y: toolCall.numberArgument("to_y"), screenNumber: screenNumber)
            ComputerControlDriver.drag(fromAppKitGlobalPoint: startPoint, toAppKitGlobalPoint: endPoint)
            pointerLocationLeftByAgent = endPoint
            return try await makeScreenshotResult(for: toolCall, leadingText: "Dragged. Screen now:", settleSeconds: 0.6)

        case "wait":
            let waitSeconds = min(max(toolCall.numberArgument("seconds") ?? 1, 0.5), 10)
            try await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            return try await makeScreenshotResult(for: toolCall, leadingText: "Waited \(waitSeconds)s. Screen now:")

        case "open_url":
            guard let targetURL = URL(string: toolCall.stringArgument("url") ?? ""),
                  let urlScheme = targetURL.scheme?.lowercased(),
                  urlScheme == "http" || urlScheme == "https" else {
                return makeResult(toolCall, "Only http(s) URLs can be opened.", isError: true)
            }
            NSWorkspace.shared.open(targetURL)
            return try await makeScreenshotResult(for: toolCall, leadingText: "Opened \(targetURL.absoluteString). Screen now:", settleSeconds: 2.0)

        case "open_application":
            let applicationName = toolCall.stringArgument("name") ?? ""
            let openOutcome = await ShellCommandRunner.run(
                command: "open -a \(Self.shellQuoted(applicationName))",
                workingDirectoryURL: workspaceFolderURL,
                timeoutSeconds: 15
            )
            guard openOutcome.exitCode == 0 else {
                return makeResult(toolCall, "Couldn't open \"\(applicationName)\": \(openOutcome.combinedOutput)", isError: true)
            }
            return try await makeScreenshotResult(for: toolCall, leadingText: "Opened \(applicationName). Screen now:", settleSeconds: 2.0)

        default:
            if let toolBinding = mcpToolBindings.first(where: { $0.exposedToolName == toolCall.name }) {
                let toolOutput = try await mcpConnectorManager.callTool(toolBinding, arguments: toolCall.argumentsDictionary)
                let truncatedToolText = toolOutput.text.count > 30_000 ? String(toolOutput.text.prefix(30_000)) + "\n[…truncated]" : toolOutput.text
                return makeResult(toolCall, truncatedToolText.isEmpty ? "(no text output)" : truncatedToolText, images: toolOutput.imageAttachments, isError: toolOutput.isError)
            }
            return makeResult(toolCall, "There's no tool called \(toolCall.name).", isError: true)
        }
    }

    // MARK: Helpers

    /// Relative paths live in the workspace; "~" expands to the home folder.
    private func resolvePath(_ rawPath: String) -> URL {
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.isEmpty || trimmedPath == "." {
            return workspaceFolderURL
        }
        let expandedPath = (trimmedPath as NSString).expandingTildeInPath
        if expandedPath.hasPrefix("/") {
            return URL(fileURLWithPath: expandedPath).standardizedFileURL
        }
        return workspaceFolderURL.appendingPathComponent(expandedPath).standardizedFileURL
    }

    private func ensurePathIsReadable(_ fileURL: URL) throws {
        let standardizedPath = fileURL.standardizedFileURL.path
        for sensitivePathFragment in Self.sensitivePathFragments where standardizedPath.contains(sensitivePathFragment) {
            throw MCPClientError(message: "That location holds credentials or private app data, so agents can't read it.")
        }
    }

    private static func shellQuoted(_ rawText: String) -> String {
        "'" + rawText.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// If the pointer isn't where the agent left it, the user grabbed the mouse.
    private func checkForUserTakeover(_ toolCall: AIToolCall) -> AIToolResult? {
        guard let pointerLocationLeftByAgent else { return nil }
        let currentPointerLocation = NSEvent.mouseLocation
        let distanceMoved = hypot(currentPointerLocation.x - pointerLocationLeftByAgent.x, currentPointerLocation.y - pointerLocationLeftByAgent.y)
        guard distanceMoved > 40 else { return nil }
        didUserTakeBackControl = true
        return makeResult(toolCall, "The user moved the mouse and took back control. Stop now.", isError: true)
    }

    private func refreshScreenCaptures() async throws -> [CompanionScreenCapture] {
        guard let captureScreens else {
            throw MCPClientError(message: "Screen capture isn't available.")
        }
        latestScreenCaptures = try await captureScreens()
        return latestScreenCaptures
    }

    private func resolveScreenshotPoint(x: Double?, y: Double?, screenNumber: Int?) async throws -> (CGPoint, CGRect) {
        guard let x, let y else {
            throw MCPClientError(message: "x and y are required.")
        }
        if latestScreenCaptures.isEmpty {
            _ = try await refreshScreenCaptures()
        }
        guard let targetScreenCapture = CompanionScreenCaptureUtility.targetScreenCapture(forScreenNumber: screenNumber, in: latestScreenCaptures) else {
            throw MCPClientError(message: "No screen to act on.")
        }
        let globalPoint = CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(screenshotX: x, screenshotY: y, screenCapture: targetScreenCapture)
        return (globalPoint, targetScreenCapture.displayFrame)
    }

    private func makeScreenshotResult(for toolCall: AIToolCall, leadingText: String, settleSeconds: Double = 0) async throws -> AIToolResult {
        if settleSeconds > 0 {
            try await Task.sleep(nanoseconds: UInt64(settleSeconds * 1_000_000_000))
        }
        let screenCaptures = try await refreshScreenCaptures()
        let screenDescriptions = screenCaptures.enumerated().map { captureIndex, screenCapture in
            "screen\(captureIndex + 1): \(screenCapture.label), \(screenCapture.screenshotWidthInPixels)x\(screenCapture.screenshotHeightInPixels) pixels"
        }
        return makeResult(
            toolCall,
            leadingText + "\n" + screenDescriptions.joined(separator: "\n"),
            images: CompanionScreenCaptureUtility.makeLabeledImageAttachments(from: screenCaptures)
        )
    }
}

// MARK: - Shell

nonisolated struct ShellCommandOutcome {
    let exitCode: Int32
    let combinedOutput: String
    let didTimeOut: Bool
}

/// Runs a command through the user's login shell without blocking the main
/// thread, reading output as it arrives so large outputs can't deadlock.
nonisolated enum ShellCommandRunner {
    private nonisolated final class OutputCollector: @unchecked Sendable {
        private let collectorLock = NSLock()
        private var collectedData = Data()

        func append(_ newData: Data) {
            collectorLock.withLock {
                collectedData.append(newData)
                // Keep only the tail if a command is extremely chatty.
                if collectedData.count > 2_000_000 {
                    collectedData.removeFirst(collectedData.count - 1_000_000)
                }
            }
        }

        var collectedText: String {
            collectorLock.withLock { String(decoding: collectedData, as: UTF8.self) }
        }
    }

    /// Set from the timeout timer's queue and read from the termination handler's queue.
    private nonisolated final class TimeoutFlag: @unchecked Sendable {
        private let flagLock = NSLock()
        private var hasTimedOutValue = false

        func markTimedOut() {
            flagLock.withLock { hasTimedOutValue = true }
        }

        var hasTimedOut: Bool {
            flagLock.withLock { hasTimedOutValue }
        }
    }

    static func run(command: String, workingDirectoryURL: URL, timeoutSeconds: Double) async -> ShellCommandOutcome {
        let shellProcess = Process()
        shellProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shellProcess.arguments = ["-l", "-c", command]
        shellProcess.currentDirectoryURL = workingDirectoryURL
        let outputPipe = Pipe()
        shellProcess.standardOutput = outputPipe
        shellProcess.standardError = outputPipe
        shellProcess.standardInput = FileHandle.nullDevice

        let outputCollector = OutputCollector()
        outputPipe.fileHandleForReading.readabilityHandler = { readableHandle in
            outputCollector.append(readableHandle.availableData)
        }

        let timeoutFlag = TimeoutFlag()
        return await withCheckedContinuation { continuation in
            shellProcess.terminationHandler = { finishedProcess in
                outputPipe.fileHandleForReading.readabilityHandler = nil
                let remainingData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                outputCollector.append(remainingData)
                var fullOutput = outputCollector.collectedText
                if fullOutput.count > 12_000 {
                    fullOutput = "[…earlier output truncated]\n" + String(fullOutput.suffix(12_000))
                }
                continuation.resume(returning: ShellCommandOutcome(
                    exitCode: finishedProcess.terminationStatus,
                    combinedOutput: fullOutput,
                    didTimeOut: timeoutFlag.hasTimedOut
                ))
            }

            do {
                try shellProcess.run()
            } catch {
                shellProcess.terminationHandler = nil
                continuation.resume(returning: ShellCommandOutcome(exitCode: -1, combinedOutput: "Couldn't start the shell: \(error.localizedDescription)", didTimeOut: false))
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                if shellProcess.isRunning {
                    timeoutFlag.markTimedOut()
                    shellProcess.terminate()
                }
            }
        }
    }
}
