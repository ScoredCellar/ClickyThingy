//
//  AssistantResponseTagParser.swift
//  leanring-buddy
//
//  The voice model talks in plain speech, but it can append small action
//  tags that Clicky executes instead of reading aloud. This file defines
//  that tag language and parses it. Coordinates are always in the pixel
//  space of the screenshot the model saw (top-left origin); CompanionManager
//  maps them onto real displays.
//
//  Single tags:
//    [POINT:x,y:label:screenN]            fly the buddy to a spot and point
//    [POINT:none]
//    [CIRCLE:x,y,radius:label:screenN]    draw a hand-drawn circle
//    [ARROW:x1,y1,x2,y2:label:screenN]    draw an arrow ending at x2,y2
//    [BOX:x,y,width,height:label:screenN] draw a highlight box
//    [UNDERLINE:x1,y1,x2,y2:screenN]      underline something
//    [STEP:2/5]                           walkthrough step 2 of about 5
//    [DONE]                               walkthrough finished
//    [SUGGEST:follow-up question]         next-step pill (up to 3)
//    [KEY:cmd+shift+t]                    press a keyboard shortcut
//    [CLICK:x,y:screenN]                  click for the user (with permission)
//    [OPEN_URL:https://…]                 open a link
//
//  Block tags (free text between an opening and closing tag):
//    [TYPE]text[/TYPE]                               type into the focused field
//    [REPLACE_SELECTION]text[/REPLACE_SELECTION]     replace the selected text
//    [AGENT]task description[/AGENT]                 start a background agent
//    [DRIVE]task description[/DRIVE]                 let Clicky operate the computer
//    [ROUTINE]{json}[/ROUTINE]                       create a scheduled routine
//    [REMEMBER]durable fact or preference[/REMEMBER] save to memory
//

import Foundation

nonisolated struct ScreenPointTarget: Equatable {
    let x: Double
    let y: Double
    let label: String?
    /// 1-based screen number from the screenshot labels, or nil for the cursor's screen.
    let screenNumber: Int?
}

nonisolated enum ScreenAnnotationShape: Equatable {
    case circle(centerX: Double, centerY: Double, radius: Double)
    case arrow(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case box(x: Double, y: Double, width: Double, height: Double)
    case underline(fromX: Double, fromY: Double, toX: Double, toY: Double)
}

nonisolated struct ScreenAnnotationCommand: Equatable {
    let shape: ScreenAnnotationShape
    let label: String?
    let screenNumber: Int?
}

nonisolated struct WalkthroughStepMarker: Equatable {
    let stepNumber: Int
    let estimatedTotalSteps: Int?
}

nonisolated struct ParsedAssistantResponse {
    var spokenText: String = ""
    var pointTarget: ScreenPointTarget?
    var annotations: [ScreenAnnotationCommand] = []
    var walkthroughStep: WalkthroughStepMarker?
    var isWalkthroughComplete = false
    var suggestions: [String] = []
    var textToType: String?
    var replacementForSelectedText: String?
    var agentTaskDescriptions: [String] = []
    var driveTaskDescription: String?
    var routineDefinitionJSONStrings: [String] = []
    var memoriesToSave: [String] = []
    var keyboardShortcutsToPress: [String] = []
    var clickTargets: [ScreenPointTarget] = []
    var urlsToOpen: [String] = []
}

nonisolated enum AssistantResponseTagParser {
    static let blockTagNames = ["TYPE", "REPLACE_SELECTION", "AGENT", "DRIVE", "ROUTINE", "REMEMBER"]
    static let singleTagNames = ["POINT", "CIRCLE", "ARROW", "BOX", "UNDERLINE", "STEP", "DONE", "SUGGEST", "KEY", "CLICK", "OPEN_URL"]

    private static let blockTagRegularExpression: NSRegularExpression = {
        let alternation = blockTagNames.joined(separator: "|")
        // (?s) lets the body span lines; the backreference makes sure the
        // closing tag matches the opening one.
        return try! NSRegularExpression(pattern: "(?s)\\[(\(alternation))\\](.*?)\\[/\\1\\]", options: [])
    }()

    private static let singleTagRegularExpression: NSRegularExpression = {
        let alternation = singleTagNames.joined(separator: "|")
        return try! NSRegularExpression(pattern: "\\[(\(alternation))(?::([^\\]\\n]*))?\\]", options: [])
    }()

    static func parse(_ rawResponseText: String) -> ParsedAssistantResponse {
        var parsedResponse = ParsedAssistantResponse()
        var remainingText = rawResponseText

        // 1. Block tags first, because their bodies may contain brackets.
        let blockMatches = blockTagRegularExpression.matches(
            in: remainingText,
            range: NSRange(remainingText.startIndex..., in: remainingText)
        )
        for blockMatch in blockMatches {
            guard let tagNameRange = Range(blockMatch.range(at: 1), in: remainingText),
                  let tagBodyRange = Range(blockMatch.range(at: 2), in: remainingText) else {
                continue
            }
            let tagName = String(remainingText[tagNameRange])
            let tagBody = String(remainingText[tagBodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tagBody.isEmpty else { continue }

            switch tagName {
            case "TYPE":
                parsedResponse.textToType = tagBody
            case "REPLACE_SELECTION":
                parsedResponse.replacementForSelectedText = tagBody
            case "AGENT":
                parsedResponse.agentTaskDescriptions.append(tagBody)
            case "DRIVE":
                parsedResponse.driveTaskDescription = tagBody
            case "ROUTINE":
                parsedResponse.routineDefinitionJSONStrings.append(tagBody)
            case "REMEMBER":
                parsedResponse.memoriesToSave.append(tagBody)
            default:
                break
            }
        }
        remainingText = blockTagRegularExpression.stringByReplacingMatches(
            in: remainingText,
            range: NSRange(remainingText.startIndex..., in: remainingText),
            withTemplate: " "
        )

        // 2. Single tags.
        let singleMatches = singleTagRegularExpression.matches(
            in: remainingText,
            range: NSRange(remainingText.startIndex..., in: remainingText)
        )
        for singleMatch in singleMatches {
            guard let tagNameRange = Range(singleMatch.range(at: 1), in: remainingText) else { continue }
            let tagName = String(remainingText[tagNameRange])
            var tagPayload = ""
            if let tagPayloadRange = Range(singleMatch.range(at: 2), in: remainingText) {
                tagPayload = String(remainingText[tagPayloadRange]).trimmingCharacters(in: .whitespaces)
            }
            applySingleTag(named: tagName, payload: tagPayload, to: &parsedResponse)
        }
        remainingText = singleTagRegularExpression.stringByReplacingMatches(
            in: remainingText,
            range: NSRange(remainingText.startIndex..., in: remainingText),
            withTemplate: " "
        )

        parsedResponse.spokenText = normalizeSpokenWhitespace(remainingText)
        return parsedResponse
    }

    private static func applySingleTag(named tagName: String, payload: String, to parsedResponse: inout ParsedAssistantResponse) {
        switch tagName {
        case "POINT":
            guard parsedResponse.pointTarget == nil,
                  payload.lowercased() != "none",
                  let coordinatePayload = parseCoordinatePayload(payload),
                  coordinatePayload.numbers.count >= 2 else {
                return
            }
            parsedResponse.pointTarget = ScreenPointTarget(
                x: coordinatePayload.numbers[0],
                y: coordinatePayload.numbers[1],
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            )

        case "CIRCLE":
            guard let coordinatePayload = parseCoordinatePayload(payload), coordinatePayload.numbers.count >= 2 else { return }
            let radius = coordinatePayload.numbers.count >= 3 ? coordinatePayload.numbers[2] : 40
            parsedResponse.annotations.append(ScreenAnnotationCommand(
                shape: .circle(centerX: coordinatePayload.numbers[0], centerY: coordinatePayload.numbers[1], radius: max(radius, 8)),
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            ))

        case "ARROW":
            guard let coordinatePayload = parseCoordinatePayload(payload), coordinatePayload.numbers.count >= 4 else { return }
            parsedResponse.annotations.append(ScreenAnnotationCommand(
                shape: .arrow(
                    fromX: coordinatePayload.numbers[0],
                    fromY: coordinatePayload.numbers[1],
                    toX: coordinatePayload.numbers[2],
                    toY: coordinatePayload.numbers[3]
                ),
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            ))

        case "BOX":
            guard let coordinatePayload = parseCoordinatePayload(payload), coordinatePayload.numbers.count >= 4 else { return }
            parsedResponse.annotations.append(ScreenAnnotationCommand(
                shape: .box(
                    x: coordinatePayload.numbers[0],
                    y: coordinatePayload.numbers[1],
                    width: max(coordinatePayload.numbers[2], 4),
                    height: max(coordinatePayload.numbers[3], 4)
                ),
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            ))

        case "UNDERLINE":
            guard let coordinatePayload = parseCoordinatePayload(payload), coordinatePayload.numbers.count >= 4 else { return }
            parsedResponse.annotations.append(ScreenAnnotationCommand(
                shape: .underline(
                    fromX: coordinatePayload.numbers[0],
                    fromY: coordinatePayload.numbers[1],
                    toX: coordinatePayload.numbers[2],
                    toY: coordinatePayload.numbers[3]
                ),
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            ))

        case "STEP":
            let stepComponents = payload.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let stepNumber = stepComponents.first.flatMap({ Int($0) }) else { return }
            let estimatedTotalSteps = stepComponents.count > 1 ? Int(stepComponents[1]) : nil
            parsedResponse.walkthroughStep = WalkthroughStepMarker(stepNumber: stepNumber, estimatedTotalSteps: estimatedTotalSteps)

        case "DONE":
            parsedResponse.isWalkthroughComplete = true

        case "SUGGEST":
            let suggestionText = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if !suggestionText.isEmpty && parsedResponse.suggestions.count < 3 {
                parsedResponse.suggestions.append(suggestionText)
            }

        case "KEY":
            let keyboardShortcut = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if !keyboardShortcut.isEmpty {
                parsedResponse.keyboardShortcutsToPress.append(keyboardShortcut)
            }

        case "CLICK":
            guard let coordinatePayload = parseCoordinatePayload(payload), coordinatePayload.numbers.count >= 2 else { return }
            parsedResponse.clickTargets.append(ScreenPointTarget(
                x: coordinatePayload.numbers[0],
                y: coordinatePayload.numbers[1],
                label: coordinatePayload.label,
                screenNumber: coordinatePayload.screenNumber
            ))

        case "OPEN_URL":
            let urlString = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if urlString.lowercased().hasPrefix("http://") || urlString.lowercased().hasPrefix("https://") {
                parsedResponse.urlsToOpen.append(urlString)
            }

        default:
            break
        }
    }

    private struct CoordinatePayload {
        let numbers: [Double]
        let label: String?
        let screenNumber: Int?
    }

    /// Parses "x,y[,more]:optional label:screenN". The label and screen
    /// segments may appear in either order and are both optional.
    private static func parseCoordinatePayload(_ payload: String) -> CoordinatePayload? {
        let payloadSegments = payload.components(separatedBy: ":")
        guard let numberSegment = payloadSegments.first else { return nil }

        let numbers = numberSegment
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !numbers.isEmpty else { return nil }

        var label: String?
        var screenNumber: Int?
        var labelSegments: [String] = []
        for extraSegment in payloadSegments.dropFirst() {
            let trimmedSegment = extraSegment.trimmingCharacters(in: .whitespaces)
            if trimmedSegment.lowercased().hasPrefix("screen"),
               let parsedScreenNumber = Int(trimmedSegment.dropFirst("screen".count)) {
                screenNumber = parsedScreenNumber
            } else if !trimmedSegment.isEmpty {
                labelSegments.append(trimmedSegment)
            }
        }
        if !labelSegments.isEmpty {
            label = labelSegments.joined(separator: ": ")
        }

        return CoordinatePayload(numbers: numbers, label: label, screenNumber: screenNumber)
    }

    /// Collapses the gaps left behind by removed tags without trimming
    /// mid-stream text in a way that would shift already-spoken prefixes.
    static func normalizeSpokenWhitespace(_ text: String) -> String {
        var normalizedText = ""
        var previousCharacterWasSpace = false
        for character in text {
            if character == " " || character == "\t" {
                if !previousCharacterWasSpace {
                    normalizedText.append(" ")
                }
                previousCharacterWasSpace = true
            } else {
                normalizedText.append(character)
                previousCharacterWasSpace = false
            }
        }
        return normalizedText
            .replacingOccurrences(of: " .", with: ".")
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: " ?", with: "?")
            .replacingOccurrences(of: " !", with: "!")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The part of a still-streaming response that is safe to speak: complete
    /// tags removed, and everything from an unfinished tag onward held back.
    static func speakablePrefix(ofStreamingText streamingText: String) -> String {
        var cutoffText = streamingText

        // Hold back an unclosed block tag (its closing tag hasn't arrived yet).
        for blockTagName in blockTagNames {
            let openingTag = "[\(blockTagName)]"
            let closingTag = "[/\(blockTagName)]"
            var searchStartIndex = cutoffText.startIndex
            while let openingRange = cutoffText.range(of: openingTag, range: searchStartIndex..<cutoffText.endIndex) {
                if let closingRange = cutoffText.range(of: closingTag, range: openingRange.upperBound..<cutoffText.endIndex) {
                    searchStartIndex = closingRange.upperBound
                } else {
                    cutoffText = String(cutoffText[..<openingRange.lowerBound])
                    break
                }
            }
        }

        // Remove complete tags.
        var cleanedText = blockTagRegularExpression.stringByReplacingMatches(
            in: cutoffText,
            range: NSRange(cutoffText.startIndex..., in: cutoffText),
            withTemplate: " "
        )
        cleanedText = singleTagRegularExpression.stringByReplacingMatches(
            in: cleanedText,
            range: NSRange(cleanedText.startIndex..., in: cleanedText),
            withTemplate: " "
        )

        // Hold back anything after a '[' that hasn't closed yet (a tag in progress).
        if let lastOpeningBracketIndex = cleanedText.lastIndex(of: "["),
           !cleanedText[lastOpeningBracketIndex...].contains("]") {
            cleanedText = String(cleanedText[..<lastOpeningBracketIndex])
        }

        var collapsedText = ""
        var previousCharacterWasSpace = false
        for character in cleanedText {
            if character == " " || character == "\t" {
                if !previousCharacterWasSpace {
                    collapsedText.append(" ")
                }
                previousCharacterWasSpace = true
            } else {
                collapsedText.append(character)
                previousCharacterWasSpace = false
            }
        }
        return collapsedText
    }
}

/// Splits a streaming reply into sentence-sized chunks so text-to-speech can
/// start talking after the first sentence instead of waiting for the whole
/// answer — the main trick behind fast-feeling voice replies.
nonisolated final class StreamingSpeechChunker {
    private var numberOfSpeakableCharactersAlreadyEmitted = 0
    private var hasEmittedFirstChunk = false

    /// Short sentences get merged with the next one so playback doesn't sound choppy.
    private let minimumChunkLength = 40
    /// …except the very first, which should start as soon as possible.
    private let minimumFirstChunkLength = 12

    func consumeStreamingText(_ accumulatedRawText: String) -> [String] {
        let speakableText = AssistantResponseTagParser.speakablePrefix(ofStreamingText: accumulatedRawText)
        return extractCompletedChunks(from: speakableText, isFinal: false)
    }

    func finish(withFinalRawText finalRawText: String) -> [String] {
        let speakableText = AssistantResponseTagParser.speakablePrefix(ofStreamingText: finalRawText)
        return extractCompletedChunks(from: speakableText, isFinal: true)
    }

    private func extractCompletedChunks(from speakableText: String, isFinal: Bool) -> [String] {
        let speakableCharacters = Array(speakableText)
        guard numberOfSpeakableCharactersAlreadyEmitted < speakableCharacters.count else { return [] }

        var emittedChunks: [String] = []
        var chunkStartIndex = numberOfSpeakableCharactersAlreadyEmitted
        var scanIndex = chunkStartIndex

        while scanIndex < speakableCharacters.count {
            let character = speakableCharacters[scanIndex]
            let isSentenceTerminator = character == "." || character == "!" || character == "?" || character == "…" || character == "\n"
            let nextCharacterIsWhitespace = scanIndex + 1 < speakableCharacters.count
                && (speakableCharacters[scanIndex + 1] == " " || speakableCharacters[scanIndex + 1] == "\n")
            let isBoundary = isSentenceTerminator && (character == "\n" || nextCharacterIsWhitespace)

            if isBoundary {
                let candidateChunk = String(speakableCharacters[chunkStartIndex...scanIndex])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let requiredLength = hasEmittedFirstChunk ? minimumChunkLength : minimumFirstChunkLength
                if candidateChunk.count >= requiredLength {
                    emittedChunks.append(candidateChunk)
                    hasEmittedFirstChunk = true
                    chunkStartIndex = scanIndex + 1
                }
            }
            scanIndex += 1
        }

        if isFinal && chunkStartIndex < speakableCharacters.count {
            let finalChunk = String(speakableCharacters[chunkStartIndex...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalChunk.isEmpty {
                emittedChunks.append(finalChunk)
            }
            chunkStartIndex = speakableCharacters.count
        }

        numberOfSpeakableCharactersAlreadyEmitted = chunkStartIndex
        return emittedChunks
    }
}
