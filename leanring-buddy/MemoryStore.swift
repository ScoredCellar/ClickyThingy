//
//  MemoryStore.swift
//  leanring-buddy
//
//  Clicky's long-term memory, kept as two plain Markdown files the user can
//  read and edit (Settings → Memory, or in Finder):
//
//    PROFILE.md   durable facts and preferences ("prefers short answers",
//                 "is learning Final Cut", "name is George")
//    VOLATILE.md  a rolling log of recent conversations as short text
//                 summaries, so Clicky has context across sessions
//
//  Screenshots are never stored — only short text summaries.
//

import Combine
import Foundation

@MainActor
final class MemoryStore: ObservableObject {
    static let shared = MemoryStore()

    @Published private(set) var profileText: String = ""
    @Published private(set) var volatileText: String = ""

    let memoryFolderURL: URL
    private let profileFileURL: URL
    private let volatileFileURL: URL

    private static let maximumVolatileLineCount = 60
    private static let volatileLinesIncludedInPrompt = 14
    private static let maximumProfileCharactersInPrompt = 4000

    private init() {
        memoryFolderURL = ClickyStoragePaths.applicationSupportFolderURL.appendingPathComponent("Memory", isDirectory: true)
        try? FileManager.default.createDirectory(at: memoryFolderURL, withIntermediateDirectories: true)
        profileFileURL = memoryFolderURL.appendingPathComponent("PROFILE.md")
        volatileFileURL = memoryFolderURL.appendingPathComponent("VOLATILE.md")
        reloadFromDisk()
    }

    func reloadFromDisk() {
        profileText = (try? String(contentsOf: profileFileURL, encoding: .utf8)) ?? ""
        volatileText = (try? String(contentsOf: volatileFileURL, encoding: .utf8)) ?? ""
    }

    // MARK: - Writing

    /// Adds a durable fact or preference, skipping near-duplicates.
    func rememberProfileFact(_ fact: String) {
        let trimmedFact = fact
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard !trimmedFact.isEmpty else { return }

        let normalizedNewFact = trimmedFact.lowercased()
        let existingFacts = profileText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-• ")).lowercased() }
        guard !existingFacts.contains(normalizedNewFact) else { return }

        var updatedProfileText = profileText
        if updatedProfileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updatedProfileText = "# What Clicky knows about you\n\n"
        } else if !updatedProfileText.hasSuffix("\n") {
            updatedProfileText += "\n"
        }
        updatedProfileText += "- \(trimmedFact)\n"
        saveProfileText(updatedProfileText)
        print("🧠 Memory: remembered \"\(trimmedFact)\"")
    }

    /// Logs a one-line summary of an exchange (text only, truncated).
    func recordInteractionSummary(userRequest: String, assistantReply: String, applicationName: String?) {
        guard ClickySettings.shared.isMemoryEnabled else { return }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
        let timestampText = dateFormatter.string(from: Date())

        let shortenedUserRequest = Self.shorten(userRequest, maximumLength: 140)
        let shortenedAssistantReply = Self.shorten(assistantReply, maximumLength: 160)
        let applicationSuffix = applicationName.map { " (in \($0))" } ?? ""
        let newLogLine = "- \(timestampText)\(applicationSuffix): asked \"\(shortenedUserRequest)\" → \(shortenedAssistantReply)"

        var logLines = volatileText
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("- ") }
        logLines.append(newLogLine)
        if logLines.count > Self.maximumVolatileLineCount {
            logLines.removeFirst(logLines.count - Self.maximumVolatileLineCount)
        }
        saveVolatileText("# Recent activity\n\n" + logLines.joined(separator: "\n") + "\n")
    }

    func saveProfileText(_ newProfileText: String) {
        profileText = newProfileText
        try? newProfileText.write(to: profileFileURL, atomically: true, encoding: .utf8)
    }

    func saveVolatileText(_ newVolatileText: String) {
        volatileText = newVolatileText
        try? newVolatileText.write(to: volatileFileURL, atomically: true, encoding: .utf8)
    }

    func clearAllMemory() {
        saveProfileText("")
        saveVolatileText("")
    }

    // MARK: - Prompt

    /// The memory section injected into Clicky's system prompt, or nil when empty/disabled.
    func makeSystemPromptSection() -> String? {
        guard ClickySettings.shared.isMemoryEnabled else { return nil }

        var promptSections: [String] = []
        let trimmedProfileText = profileText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedProfileText.isEmpty {
            promptSections.append("what you know about the user (follow their stated preferences):\n\(String(trimmedProfileText.prefix(Self.maximumProfileCharactersInPrompt)))")
        }

        let recentLogLines = volatileText
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("- ") }
            .suffix(Self.volatileLinesIncludedInPrompt)
        if !recentLogLines.isEmpty {
            promptSections.append("recent activity from earlier sessions (for context only, don't bring it up unless relevant):\n\(recentLogLines.joined(separator: "\n"))")
        }

        return promptSections.isEmpty ? nil : promptSections.joined(separator: "\n\n")
    }

    private static func shorten(_ text: String, maximumLength: Int) -> String {
        let singleLineText = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLineText.count > maximumLength else { return singleLineText }
        return String(singleLineText.prefix(maximumLength)) + "…"
    }
}
