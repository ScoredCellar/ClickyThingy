//
//  ClickyFeatureLogicTests.swift
//  leanring-buddyTests
//
//  Tests for the pure logic behind the HeyClicky-style features: the action
//  tag language, sentence-by-sentence speech chunking, hotkey recognition,
//  routine schedules, provider URLs, and the agent web helpers.
//

import Foundation
import Testing
@testable import leanring_buddy

@MainActor
struct ClickyFeatureLogicTests {

    // MARK: - Action Tags

    @Test func pointAndDrawingTagsAreParsedAndStrippedFromSpeech() {
        let parsedResponse = AssistantResponseTagParser.parse(
            "the color inspector is up top. [POINT:1100,42:color inspector] [CIRCLE:1100,42,30:here:screen2] [SUGGEST:how do i use curves?]"
        )

        #expect(parsedResponse.spokenText == "the color inspector is up top.")
        #expect(parsedResponse.pointTarget == ScreenPointTarget(x: 1100, y: 42, label: "color inspector", screenNumber: nil))
        #expect(parsedResponse.annotations.count == 1)
        #expect(parsedResponse.annotations.first?.screenNumber == 2)
        #expect(parsedResponse.suggestions == ["how do i use curves?"])
    }

    @Test func blockTagsKeepTheirFullBody() {
        let parsedResponse = AssistantResponseTagParser.parse(
            "on it. [AGENT]compare espresso [machines] under $500[/AGENT] [TYPE]Hello there[/TYPE] [REMEMBER]prefers short answers[/REMEMBER] [STEP:2/5]"
        )

        #expect(parsedResponse.spokenText == "on it.")
        #expect(parsedResponse.agentTaskDescriptions == ["compare espresso [machines] under $500"])
        #expect(parsedResponse.textToType == "Hello there")
        #expect(parsedResponse.memoriesToSave == ["prefers short answers"])
        #expect(parsedResponse.walkthroughStep == WalkthroughStepMarker(stepNumber: 2, estimatedTotalSteps: 5))
    }

    @Test func pointNoneProducesNoTarget() {
        let parsedResponse = AssistantResponseTagParser.parse("html is the skeleton of a web page. [POINT:none]")
        #expect(parsedResponse.pointTarget == nil)
        #expect(parsedResponse.spokenText == "html is the skeleton of a web page.")
    }

    // MARK: - Speech Chunking

    @Test func streamingChunksNeverIncludeTagsOrBlockBodies() {
        let fullReply = "sure thing. this is the first real sentence of the answer! [TYPE]Dear Bob, hello.[/TYPE] and a second sentence that is long enough to stand alone. [POINT:1,2:x]"
        let speechChunker = StreamingSpeechChunker()
        var emittedChunks: [String] = []
        for prefixLength in stride(from: 1, through: fullReply.count, by: 2) {
            emittedChunks += speechChunker.consumeStreamingText(String(fullReply.prefix(prefixLength)))
        }
        emittedChunks += speechChunker.finish(withFinalRawText: fullReply)

        let spokenText = emittedChunks.joined(separator: " ")
        #expect(!spokenText.contains("["))
        #expect(!spokenText.contains("Dear Bob"))
        #expect(spokenText.contains("first real sentence"))
        #expect(spokenText.contains("second sentence"))
    }

    // MARK: - Hotkeys

    @Test func hotkeyRecognizerHandlesChordsAndDoubleTaps() {
        let hotkeyRecognizer = ClickyHotkeyRecognizer(configuration: ClickyHotkeyConfiguration(
            pushToTalkChord: .controlOption,
            dictationChord: .functionControl,
            textInputTrigger: .doubleTapControl
        ))
        let control = ModifierFlagMasks.control
        let option = ModifierFlagMasks.option

        var recognizedEvents: [ClickyHotkeyEvent] = []
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control, timestamp: 0)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control | option, timestamp: 0.1)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: 0, timestamp: 1)
        #expect(recognizedEvents == [.pushToTalkPressed, .pushToTalkReleased])

        recognizedEvents = []
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control, timestamp: 5)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: 0, timestamp: 5.1)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control, timestamp: 5.25)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: 0, timestamp: 5.35)
        #expect(recognizedEvents == [.textInputRequested])
    }

    @Test func controlShortcutsDoNotCountAsDoubleTap() {
        let hotkeyRecognizer = ClickyHotkeyRecognizer(configuration: ClickyHotkeyConfiguration(
            pushToTalkChord: .controlOption,
            dictationChord: .functionControl,
            textInputTrigger: .doubleTapControl
        ))
        let control = ModifierFlagMasks.control
        var recognizedEvents: [ClickyHotkeyEvent] = []
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control, timestamp: 0)
        recognizedEvents += hotkeyRecognizer.handleKeyDown(keyCode: 8, modifierFlagsRawValue: control, timestamp: 0.05)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: 0, timestamp: 0.1)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: control, timestamp: 0.2)
        recognizedEvents += hotkeyRecognizer.handleModifierFlagsChanged(modifierFlagsRawValue: 0, timestamp: 0.3)
        #expect(recognizedEvents.isEmpty)
    }

    // MARK: - Routines

    @Test func weeklyRoutineFindsTheNextMatchingWeekday() throws {
        var gregorianCalendar = Calendar(identifier: .gregorian)
        gregorianCalendar.timeZone = TimeZone(identifier: "UTC")!
        // Sunday 2026-11-29 12:00 UTC
        let referenceDate = try #require(gregorianCalendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12)))
        let tuesdayAtFive = RoutineSchedule(kind: .weekly, hour: 17, minute: 0, weekdays: [3], intervalHours: 4, onceDate: nil)

        let nextRunDate = try #require(tuesdayAtFive.nextRunDate(after: referenceDate, lastRunDate: nil, creationDate: referenceDate, calendar: gregorianCalendar))
        let nextRunComponents = gregorianCalendar.dateComponents([.weekday, .hour, .day], from: nextRunDate)
        #expect(nextRunComponents.weekday == 3)
        #expect(nextRunComponents.hour == 17)
        #expect(nextRunComponents.day == 1)
    }

    @Test func routineJSONFromTheModelIsParsedForgivingly() throws {
        let parsedRoutine = try #require(RoutineDefinitionParser.parseRoutine(
            fromModelJSON: #"{"name":"news","prompt":"summarize the top AI news","schedule":{"kind":"weekly","weekdays":["tue","Thursday"],"hour":"17","minute":30}}"#
        ))
        #expect(parsedRoutine.name == "news")
        #expect(parsedRoutine.schedule.kind == .weekly)
        #expect(parsedRoutine.schedule.weekdays == [3, 5])
        #expect(parsedRoutine.schedule.hour == 17)
        #expect(parsedRoutine.schedule.minute == 30)
    }

    // MARK: - Providers and Web Tools

    @Test func providerURLsJoinWithoutDoubleSlashes() {
        #expect(AIProviderCatalog.joinURL(baseURLString: "https://api.openai.com/v1/", path: "/chat/completions")?.absoluteString
                == "https://api.openai.com/v1/chat/completions")
        #expect(AIProviderCatalog.joinURL(baseURLString: "  ", path: "/models") == nil)
    }

    @Test func endpointConfigurationExplainsMissingKey() {
        #expect(throws: AIChatClientError.self) {
            _ = try AIProviderCatalog.makeEndpointConfiguration(
                presetID: "anthropic",
                baseURLOverride: "",
                model: "claude-sonnet-5-5",
                apiKey: nil,
                reasoningEffort: "low",
                clickyWorkerAccessToken: nil
            )
        }
    }

    @Test func duckDuckGoResultsResolveRedirectLinks() {
        let sampleHTML = """
        <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fpage&amp;rut=abc">Example &amp; Co</a>
        <a class="result__snippet" href="#">A <b>great</b> page</a>
        """
        let searchResults = AgentWebTools.parseDuckDuckGoResults(html: sampleHTML)
        #expect(searchResults == [WebSearchResult(title: "Example & Co", url: "https://example.com/page", snippet: "A great page")])
    }

    @Test func htmlIsReducedToReadableText() {
        let readableText = HTMLTextExtractor.extractReadableText(
            fromHTML: "<html><head><title>Hi &amp; bye</title><script>var x=1;</script></head><body><h1>Header</h1><p>One&nbsp;two</p><ul><li>a</li></ul></body></html>"
        )
        #expect(readableText.hasPrefix("# Hi & bye"))
        #expect(readableText.contains("## Header"))
        #expect(readableText.contains("One two"))
        #expect(!readableText.contains("var x"))
    }

    @Test func connectorToolNamesAreProviderSafe() {
        let exposedToolName = MCPConnectorManager.makeExposedToolName(serverName: "My Notion!", toolName: "search.pages")
        #expect(exposedToolName == "mcp_my_notion___search_pages")
        #expect(exposedToolName.count <= 64)
    }

    @Test func directAgentCommandsAreRecognized() {
        #expect(CompanionManager.extractDirectAgentTask(from: "agent, research the best espresso machines") == "research the best espresso machines")
        #expect(CompanionManager.extractDirectAgentTask(from: "Hey Clicky agent find me flights to Lisbon") == "find me flights to Lisbon")
        #expect(CompanionManager.extractDirectAgentTask(from: "agents are confusing, what are they?") == nil)
    }
}
