//
//  RoutineManager.swift
//  leanring-buddy
//
//  Routines are prompts that run on a schedule ("every weekday at 8:30,
//  summarize the top tech news"). Each run starts a background agent.
//  They can be created by voice — the model emits a [ROUTINE]{json}[/ROUTINE]
//  tag — or in the Home window. Like HeyClicky on the Mac, routines run
//  while Clicky is open, and pause themselves after three failures in a row.
//

import Combine
import Foundation

nonisolated struct RoutineSchedule: Codable, Equatable {
    nonisolated enum Kind: String, Codable, CaseIterable, Identifiable {
        case daily
        case weekdays
        case weekly
        case everyNHours
        case once

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .daily: return "Every day"
            case .weekdays: return "Weekdays"
            case .weekly: return "Specific days"
            case .everyNHours: return "Every few hours"
            case .once: return "Once"
            }
        }
    }

    var kind: Kind
    var hour: Int
    var minute: Int
    /// Calendar weekday numbers: 1 = Sunday … 7 = Saturday. Used by `.weekly`.
    var weekdays: [Int]
    /// Used by `.everyNHours`.
    var intervalHours: Int
    /// Used by `.once`.
    var onceDate: Date?

    static func makeDefault() -> RoutineSchedule {
        RoutineSchedule(kind: .weekdays, hour: 9, minute: 0, weekdays: [2], intervalHours: 4, onceDate: nil)
    }

    /// The first moment strictly after `referenceDate` this schedule fires.
    func nextRunDate(after referenceDate: Date, lastRunDate: Date?, creationDate: Date, calendar: Calendar = .current) -> Date? {
        let clampedHour = min(max(hour, 0), 23)
        let clampedMinute = min(max(minute, 0), 59)

        func nextDate(matchingWeekday weekday: Int?) -> Date? {
            var matchingComponents = DateComponents(hour: clampedHour, minute: clampedMinute, second: 0)
            matchingComponents.weekday = weekday
            return calendar.nextDate(
                after: referenceDate,
                matching: matchingComponents,
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            )
        }

        switch kind {
        case .daily:
            return nextDate(matchingWeekday: nil)
        case .weekdays:
            return (2...6).compactMap { nextDate(matchingWeekday: $0) }.min()
        case .weekly:
            let validWeekdays = weekdays.filter { (1...7).contains($0) }
            return (validWeekdays.isEmpty ? [2] : validWeekdays).compactMap { nextDate(matchingWeekday: $0) }.min()
        case .everyNHours:
            let intervalSeconds = TimeInterval(max(intervalHours, 1) * 3600)
            var candidateDate = (lastRunDate ?? creationDate).addingTimeInterval(intervalSeconds)
            while candidateDate <= referenceDate {
                candidateDate = candidateDate.addingTimeInterval(intervalSeconds)
            }
            return candidateDate
        case .once:
            guard let onceDate, onceDate > referenceDate else { return nil }
            return onceDate
        }
    }

    var humanReadableDescription: String {
        let timeText = String(format: "%d:%02d", hour, minute)
        let weekdayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        switch kind {
        case .daily:
            return "Every day at \(timeText)"
        case .weekdays:
            return "Weekdays at \(timeText)"
        case .weekly:
            let dayNames = weekdays.sorted().compactMap { (1...7).contains($0) ? weekdayNames[$0 - 1] : nil }
            return "\(dayNames.joined(separator: ", ")) at \(timeText)"
        case .everyNHours:
            return "Every \(max(intervalHours, 1)) hours"
        case .once:
            guard let onceDate else { return "Once" }
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .medium
            dateFormatter.timeStyle = .short
            return "Once, \(dateFormatter.string(from: onceDate))"
        }
    }
}

nonisolated struct ClickyRoutine: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var prompt: String
    var schedule: RoutineSchedule
    var isEnabled: Bool
    var createdAt: Date
    var lastRunAt: Date?
    var lastRunSummary: String?
    var consecutiveFailureCount: Int
    var nextRunAt: Date?

    static func makeNew(name: String, prompt: String, schedule: RoutineSchedule) -> ClickyRoutine {
        let creationDate = Date()
        return ClickyRoutine(
            id: UUID(),
            name: name,
            prompt: prompt,
            schedule: schedule,
            isEnabled: true,
            createdAt: creationDate,
            lastRunAt: nil,
            lastRunSummary: nil,
            consecutiveFailureCount: 0,
            nextRunAt: schedule.nextRunDate(after: creationDate, lastRunDate: nil, creationDate: creationDate)
        )
    }
}

/// Parses the JSON the voice model writes inside [ROUTINE]…[/ROUTINE].
/// Accepts a few spellings so small formatting slips don't lose the routine.
nonisolated enum RoutineDefinitionParser {
    static func parseRoutine(fromModelJSON modelJSONText: String) -> ClickyRoutine? {
        var cleanedJSONText = modelJSONText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedJSONText.hasPrefix("```") {
            cleanedJSONText = cleanedJSONText
                .replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let jsonData = cleanedJSONText.data(using: .utf8),
              let routineObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let routinePrompt = routineObject["prompt"] as? String,
              !routinePrompt.trimmingCharacters(in: .whitespaces).isEmpty else {
            return nil
        }

        let routineName = (routineObject["name"] as? String) ?? String(routinePrompt.prefix(40))
        let scheduleObject = routineObject["schedule"] as? [String: Any] ?? routineObject

        let kindText = ((scheduleObject["kind"] as? String) ?? "daily").lowercased()
        let scheduleKind: RoutineSchedule.Kind
        switch kindText {
        case "weekdays", "weekday": scheduleKind = .weekdays
        case "weekly", "days", "specific_days": scheduleKind = .weekly
        case "every_n_hours", "everynhours", "hourly", "interval": scheduleKind = .everyNHours
        case "once", "one_time": scheduleKind = .once
        default: scheduleKind = .daily
        }

        func integerValue(_ key: String, defaultValue: Int) -> Int {
            if let numberValue = scheduleObject[key] as? NSNumber { return numberValue.intValue }
            if let stringValue = scheduleObject[key] as? String, let parsedValue = Int(stringValue) { return parsedValue }
            return defaultValue
        }

        let weekdayNumbers: [Int] = (scheduleObject["weekdays"] as? [Any] ?? []).compactMap { rawWeekday in
            if let numberValue = rawWeekday as? NSNumber { return numberValue.intValue }
            if let weekdayName = (rawWeekday as? String)?.lowercased() {
                let weekdayPrefixes = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
                if let weekdayIndex = weekdayPrefixes.firstIndex(where: { weekdayName.hasPrefix($0) }) {
                    return weekdayIndex + 1
                }
            }
            return nil
        }

        var onceDate: Date?
        if let onceDateText = scheduleObject["date"] as? String ?? scheduleObject["once_date"] as? String {
            let isoDateFormatter = ISO8601DateFormatter()
            isoDateFormatter.formatOptions = [.withInternetDateTime]
            onceDate = isoDateFormatter.date(from: onceDateText)
            if onceDate == nil {
                isoDateFormatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
                onceDate = isoDateFormatter.date(from: onceDateText)
            }
        }

        let schedule = RoutineSchedule(
            kind: scheduleKind,
            hour: integerValue("hour", defaultValue: 9),
            minute: integerValue("minute", defaultValue: 0),
            weekdays: weekdayNumbers,
            intervalHours: integerValue("interval_hours", defaultValue: integerValue("intervalHours", defaultValue: 4)),
            onceDate: onceDate
        )

        return ClickyRoutine.makeNew(name: routineName, prompt: routinePrompt, schedule: schedule)
    }
}

@MainActor
final class RoutineManager: ObservableObject {
    @Published private(set) var routines: [ClickyRoutine] = []

    /// Runs one routine (normally by starting an agent). Returns true on success.
    var runRoutineHandler: ((ClickyRoutine) async -> Bool)?

    private var schedulerTimer: Timer?
    private var routineIdentifiersCurrentlyRunning = Set<UUID>()
    private let storageFileURL = ClickyStoragePaths.fileURL(named: "routines.json")
    private static let maximumConsecutiveFailures = 3

    init() {
        loadRoutines()
    }

    func startScheduler() {
        schedulerTimer?.invalidate()
        schedulerTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.runDueRoutines()
            }
        }
        runDueRoutines()
    }

    func stopScheduler() {
        schedulerTimer?.invalidate()
        schedulerTimer = nil
    }

    // MARK: - Editing

    func addRoutine(_ newRoutine: ClickyRoutine) {
        routines.append(newRoutine)
        saveRoutines()
    }

    func updateRoutine(_ updatedRoutine: ClickyRoutine) {
        guard let routineIndex = routines.firstIndex(where: { $0.id == updatedRoutine.id }) else { return }
        var recalculatedRoutine = updatedRoutine
        recalculatedRoutine.nextRunAt = recalculatedRoutine.schedule.nextRunDate(
            after: Date(),
            lastRunDate: recalculatedRoutine.lastRunAt,
            creationDate: recalculatedRoutine.createdAt
        )
        if recalculatedRoutine.isEnabled {
            recalculatedRoutine.consecutiveFailureCount = min(recalculatedRoutine.consecutiveFailureCount, Self.maximumConsecutiveFailures - 1)
        }
        routines[routineIndex] = recalculatedRoutine
        saveRoutines()
    }

    func deleteRoutine(routineIdentifier: UUID) {
        routines.removeAll { $0.id == routineIdentifier }
        saveRoutines()
    }

    func runRoutineNow(routineIdentifier: UUID) {
        guard let routine = routines.first(where: { $0.id == routineIdentifier }) else { return }
        executeRoutine(routine)
    }

    // MARK: - Scheduling

    private func runDueRoutines() {
        guard ClickySettings.shared.areRoutinesEnabled else { return }
        let currentDate = Date()
        for routine in routines where routine.isEnabled {
            guard let nextRunAt = routine.nextRunAt, nextRunAt <= currentDate else { continue }
            executeRoutine(routine)
        }
    }

    private func executeRoutine(_ routine: ClickyRoutine) {
        guard !routineIdentifiersCurrentlyRunning.contains(routine.id) else { return }
        routineIdentifiersCurrentlyRunning.insert(routine.id)

        // Advance the schedule immediately so a slow run can't be triggered twice.
        if let routineIndex = routines.firstIndex(where: { $0.id == routine.id }) {
            routines[routineIndex].lastRunAt = Date()
            routines[routineIndex].nextRunAt = routines[routineIndex].schedule.nextRunDate(
                after: Date(),
                lastRunDate: Date(),
                creationDate: routines[routineIndex].createdAt
            )
            if routines[routineIndex].nextRunAt == nil {
                // One-time routines turn themselves off after running.
                routines[routineIndex].isEnabled = false
            }
            saveRoutines()
        }

        Task { @MainActor in
            let didSucceed = await runRoutineHandler?(routine) ?? false
            routineIdentifiersCurrentlyRunning.remove(routine.id)
            recordRunOutcome(routineIdentifier: routine.id, didSucceed: didSucceed)
        }
    }

    private func recordRunOutcome(routineIdentifier: UUID, didSucceed: Bool) {
        guard let routineIndex = routines.firstIndex(where: { $0.id == routineIdentifier }) else { return }
        if didSucceed {
            routines[routineIndex].consecutiveFailureCount = 0
            routines[routineIndex].lastRunSummary = "Succeeded"
        } else {
            routines[routineIndex].consecutiveFailureCount += 1
            routines[routineIndex].lastRunSummary = "Failed (\(routines[routineIndex].consecutiveFailureCount) in a row)"
            if routines[routineIndex].consecutiveFailureCount >= Self.maximumConsecutiveFailures {
                routines[routineIndex].isEnabled = false
                routines[routineIndex].lastRunSummary = "Paused after \(Self.maximumConsecutiveFailures) failures in a row"
            }
        }
        saveRoutines()
    }

    // MARK: - Persistence

    private func loadRoutines() {
        guard let storedData = try? Data(contentsOf: storageFileURL),
              let decodedRoutines = try? ClickyStoragePaths.makeJSONDecoder().decode([ClickyRoutine].self, from: storedData) else {
            return
        }
        let currentDate = Date()
        // Missed runs while the app was closed are skipped rather than all firing at once.
        routines = decodedRoutines.map { storedRoutine in
            var refreshedRoutine = storedRoutine
            if let storedNextRunAt = storedRoutine.nextRunAt, storedNextRunAt < currentDate.addingTimeInterval(-120) {
                refreshedRoutine.nextRunAt = storedRoutine.schedule.nextRunDate(
                    after: currentDate,
                    lastRunDate: storedRoutine.lastRunAt,
                    creationDate: storedRoutine.createdAt
                )
            }
            return refreshedRoutine
        }
    }

    private func saveRoutines() {
        guard let encodedData = try? ClickyStoragePaths.makeJSONEncoder().encode(routines) else { return }
        try? encodedData.write(to: storageFileURL, options: .atomic)
    }
}
