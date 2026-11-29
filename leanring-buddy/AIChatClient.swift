//
//  AIChatClient.swift
//  leanring-buddy
//
//  One streaming chat client for every provider. Translates the neutral
//  AIChatRequest into either the Anthropic Messages format or the OpenAI
//  Chat Completions format, streams the reply over Server-Sent Events,
//  and hands back text plus any tool calls the model made.
//
//  Replaces the old ClaudeAPI / OpenAIAPI pair so the rest of the app never
//  needs to know which company's model it is talking to.
//

import Foundation

final class AIChatClient {
    let endpointConfiguration: AIEndpointConfiguration

    /// Shared across all clients so TLS sessions and HTTP/2 connections are
    /// reused between requests (big images over a cold TLS handshake used to
    /// cause transient -1200 errors).
    private static let sharedURLSession: URLSession = {
        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 180
        sessionConfiguration.timeoutIntervalForResource = 1800
        #if os(macOS)
        sessionConfiguration.waitsForConnectivity = true
        #endif
        sessionConfiguration.urlCache = nil
        sessionConfiguration.httpCookieStorage = nil
        return URLSession(configuration: sessionConfiguration)
    }()

    private static var hostsWithWarmedUpTLS: Set<String> = []

    init(endpointConfiguration: AIEndpointConfiguration) {
        self.endpointConfiguration = endpointConfiguration
    }

    // MARK: - Public API

    /// Fires a throwaway HEAD request so the first real request (which
    /// carries a large screenshot) doesn't pay for a cold TLS handshake.
    func warmUpConnectionIfNeeded() {
        guard let host = endpointConfiguration.chatURL.host,
              !Self.hostsWithWarmedUpTLS.contains(host),
              var warmupURLComponents = URLComponents(url: endpointConfiguration.chatURL, resolvingAgainstBaseURL: false) else {
            return
        }
        Self.hostsWithWarmedUpTLS.insert(host)
        warmupURLComponents.path = "/"
        warmupURLComponents.query = nil
        guard let warmupURL = warmupURLComponents.url else { return }

        var warmupRequest = URLRequest(url: warmupURL)
        warmupRequest.httpMethod = "HEAD"
        warmupRequest.timeoutInterval = 10
        Self.sharedURLSession.dataTask(with: warmupRequest) { _, _, _ in
            // Only the handshake matters.
        }.resume()
    }

    /// Streams a chat completion. `onAccumulatedTextUpdate` receives the full
    /// visible text so far each time new text arrives (thinking is excluded).
    /// Retries automatically on provider outages and on optional parameters
    /// a particular server doesn't support.
    func streamChat(
        _ chatRequest: AIChatRequest,
        onAccumulatedTextUpdate: ((String) -> Void)? = nil
    ) async throws -> AIChatResult {
        var shouldIncludeReasoningEffort = endpointConfiguration.reasoningEffort != nil
        var shouldUseMaxCompletionTokensParameter = endpointConfiguration.usesMaxCompletionTokensParameter
        var attemptNumber = 0

        while true {
            attemptNumber += 1
            do {
                return try await performStreamingChatRequest(
                    chatRequest,
                    shouldIncludeReasoningEffort: shouldIncludeReasoningEffort,
                    shouldUseMaxCompletionTokensParameter: shouldUseMaxCompletionTokensParameter,
                    onAccumulatedTextUpdate: onAccumulatedTextUpdate
                )
            } catch let chatClientError as AIChatClientError {
                guard attemptNumber < 4 else { throw chatClientError }

                if shouldIncludeReasoningEffort && chatClientError.looksLikeUnsupportedReasoningEffortParameter {
                    print("🤖 \(endpointConfiguration.providerDisplayName): retrying without output_config.effort")
                    shouldIncludeReasoningEffort = false
                    continue
                }

                if endpointConfiguration.wireProtocol == .openAIChatCompletions
                    && chatClientError.looksLikeUnsupportedTokenLimitParameter {
                    print("🤖 \(endpointConfiguration.providerDisplayName): retrying with the other token-limit parameter name")
                    shouldUseMaxCompletionTokensParameter.toggle()
                    continue
                }

                if let httpStatusCode = chatClientError.httpStatusCode,
                   [500, 502, 503, 504, 529].contains(httpStatusCode) {
                    let backoffSeconds = Double(attemptNumber) * 1.5
                    print("🤖 \(endpointConfiguration.providerDisplayName) overloaded (HTTP \(httpStatusCode)), retrying in \(backoffSeconds)s")
                    try await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
                    continue
                }

                throw chatClientError
            }
        }
    }

    /// Asks the provider which models it offers. Works for Anthropic, OpenAI,
    /// Gemini, OpenRouter, Groq, Ollama, LM Studio and most compatible servers.
    func fetchAvailableModelIdentifiers() async throws -> [String] {
        guard let modelsURL = endpointConfiguration.modelsURL else {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: "This provider doesn't support listing models. Type the model name instead.",
                providerDisplayName: endpointConfiguration.providerDisplayName
            )
        }

        var effectiveModelsURL = modelsURL
        if endpointConfiguration.wireProtocol == .anthropicMessages,
           var modelsURLComponents = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false) {
            modelsURLComponents.queryItems = [URLQueryItem(name: "limit", value: "1000")]
            effectiveModelsURL = modelsURLComponents.url ?? modelsURL
        }

        var urlRequest = URLRequest(url: effectiveModelsURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 30
        applyStandardHeaders(to: &urlRequest)

        let (responseData, urlResponse) = try await Self.sharedURLSession.data(for: urlRequest)
        let httpStatusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(httpStatusCode) else {
            let responseBodyText = String(data: responseData, encoding: .utf8) ?? ""
            throw AIChatClientError(
                httpStatusCode: httpStatusCode,
                providerMessage: Self.extractProviderErrorMessage(fromResponseBody: responseBodyText),
                providerDisplayName: endpointConfiguration.providerDisplayName
            )
        }

        guard let responseObject = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return []
        }

        var modelIdentifiers: [String] = []
        if let modelEntries = responseObject["data"] as? [[String: Any]] {
            modelIdentifiers = modelEntries.compactMap { $0["id"] as? String }
        } else if let modelEntries = responseObject["models"] as? [[String: Any]] {
            modelIdentifiers = modelEntries.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
        }

        // Gemini's list returns ids like "models/gemini-x"; the chat endpoint wants just "gemini-x".
        let normalizedModelIdentifiers = modelIdentifiers.map { modelIdentifier -> String in
            if modelIdentifier.hasPrefix("models/") {
                return String(modelIdentifier.dropFirst("models/".count))
            }
            return modelIdentifier
        }

        return Array(Set(normalizedModelIdentifiers)).sorted()
    }

    /// Sends a tiny request to prove the URL, key and model all work.
    func sendConnectionTestMessage() async throws -> String {
        let testRequest = AIChatRequest(
            systemPrompt: "You are a connectivity check. Reply with the single word: ok",
            messages: [.userText("ping")],
            maxOutputTokens: 1024
        )
        let chatResult = try await streamChat(testRequest)
        let replyText = chatResult.assistantTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return replyText.isEmpty ? "(connected, empty reply)" : replyText
    }

    // MARK: - Request Execution

    private func performStreamingChatRequest(
        _ chatRequest: AIChatRequest,
        shouldIncludeReasoningEffort: Bool,
        shouldUseMaxCompletionTokensParameter: Bool,
        onAccumulatedTextUpdate: ((String) -> Void)?
    ) async throws -> AIChatResult {
        let requestStartDate = Date()

        var urlRequest = URLRequest(url: endpointConfiguration.chatURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 180
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyStandardHeaders(to: &urlRequest)

        let requestBody: [String: Any]
        let streamAccumulator: AIStreamAccumulating
        switch endpointConfiguration.wireProtocol {
        case .anthropicMessages:
            requestBody = AnthropicMessagesWireFormat.makeRequestBody(
                chatRequest: chatRequest,
                model: endpointConfiguration.model,
                reasoningEffort: shouldIncludeReasoningEffort ? endpointConfiguration.reasoningEffort : nil
            )
            streamAccumulator = AnthropicStreamAccumulator(providerDisplayName: endpointConfiguration.providerDisplayName)
        case .openAIChatCompletions:
            requestBody = OpenAIChatCompletionsWireFormat.makeRequestBody(
                chatRequest: chatRequest,
                model: endpointConfiguration.model,
                shouldUseMaxCompletionTokensParameter: shouldUseMaxCompletionTokensParameter
            )
            streamAccumulator = OpenAIStreamAccumulator(providerDisplayName: endpointConfiguration.providerDisplayName)
        }

        let requestBodyData = try JSONSerialization.data(withJSONObject: requestBody)
        urlRequest.httpBody = requestBodyData
        let payloadSizeInMegabytes = Double(requestBodyData.count) / 1_048_576.0
        print("🌐 \(endpointConfiguration.providerDisplayName) [\(endpointConfiguration.model)] request: \(String(format: "%.2f", payloadSizeInMegabytes))MB")

        let (responseByteStream, urlResponse) = try await Self.sharedURLSession.bytes(for: urlRequest)

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: "The server returned an invalid response.",
                providerDisplayName: endpointConfiguration.providerDisplayName
            )
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            var errorBodyLines: [String] = []
            for try await errorBodyLine in responseByteStream.lines {
                errorBodyLines.append(errorBodyLine)
                if errorBodyLines.count > 200 { break }
            }
            throw AIChatClientError(
                httpStatusCode: httpResponse.statusCode,
                providerMessage: Self.extractProviderErrorMessage(fromResponseBody: errorBodyLines.joined(separator: "\n")),
                providerDisplayName: endpointConfiguration.providerDisplayName
            )
        }

        var accumulatedVisibleText = ""
        var lastReportedVisibleText = ""
        var nonStreamingResponseBodyLines: [String] = []
        var hasSeenServerSentEvents = false

        for try await responseLine in responseByteStream.lines {
            try Task.checkCancellation()

            if responseLine.hasPrefix("data:") {
                hasSeenServerSentEvents = true
                let eventPayloadString = String(responseLine.dropFirst("data:".count))
                    .trimmingCharacters(in: .whitespaces)
                if eventPayloadString == "[DONE]" { break }

                guard let eventPayloadData = eventPayloadString.data(using: .utf8),
                      let eventPayload = try? JSONSerialization.jsonObject(with: eventPayloadData) as? [String: Any] else {
                    continue
                }

                if let textDelta = try streamAccumulator.consumeStreamEvent(eventPayload), !textDelta.isEmpty {
                    accumulatedVisibleText += textDelta
                    let textWithoutThinkingTags = Self.removingInlineThinkingTags(from: accumulatedVisibleText)
                    if textWithoutThinkingTags != lastReportedVisibleText {
                        lastReportedVisibleText = textWithoutThinkingTags
                        onAccumulatedTextUpdate?(textWithoutThinkingTags)
                    }
                }
            } else if responseLine.hasPrefix("event:") || responseLine.hasPrefix(":") || responseLine.hasPrefix("id:") || responseLine.hasPrefix("retry:") {
                hasSeenServerSentEvents = true
            } else if !hasSeenServerSentEvents {
                // Some servers ignore `stream: true` and send one JSON body.
                nonStreamingResponseBodyLines.append(responseLine)
            }
        }

        if !hasSeenServerSentEvents {
            let nonStreamingResponseBody = nonStreamingResponseBodyLines.joined(separator: "\n")
            guard let responseData = nonStreamingResponseBody.data(using: .utf8),
                  let responseObject = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                throw AIChatClientError(
                    httpStatusCode: nil,
                    providerMessage: "Couldn't read the response: \(String(nonStreamingResponseBody.prefix(300)))",
                    providerDisplayName: endpointConfiguration.providerDisplayName
                )
            }
            try streamAccumulator.consumeCompleteResponse(responseObject)
        }

        var assistantTurn = streamAccumulator.makeAssistantTurn()
        assistantTurn.text = Self.removingInlineThinkingTags(from: assistantTurn.text)

        if !hasSeenServerSentEvents {
            onAccumulatedTextUpdate?(assistantTurn.text)
        }

        return AIChatResult(
            assistantTurn: assistantTurn,
            stopReason: streamAccumulator.stopReason,
            durationSeconds: Date().timeIntervalSince(requestStartDate)
        )
    }

    private func applyStandardHeaders(to urlRequest: inout URLRequest) {
        switch endpointConfiguration.wireProtocol {
        case .anthropicMessages:
            urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let apiKey = endpointConfiguration.apiKey {
                urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            }
        case .openAIChatCompletions:
            if let apiKey = endpointConfiguration.apiKey {
                urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
        }

        for (headerName, headerValue) in endpointConfiguration.extraHeaders {
            urlRequest.setValue(headerValue, forHTTPHeaderField: headerName)
        }
    }

    // MARK: - Helpers

    /// Pulls the human-readable message out of the many error JSON shapes
    /// providers use, falling back to the raw body.
    static func extractProviderErrorMessage(fromResponseBody responseBody: String) -> String {
        let trimmedResponseBody = responseBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let responseData = trimmedResponseBody.data(using: .utf8),
              let responseObject = try? JSONSerialization.jsonObject(with: responseData) else {
            return String(trimmedResponseBody.prefix(500))
        }

        if let responseDictionary = responseObject as? [String: Any] {
            if let errorDictionary = responseDictionary["error"] as? [String: Any],
               let errorMessage = errorDictionary["message"] as? String {
                return errorMessage
            }
            if let errorString = responseDictionary["error"] as? String {
                return errorString
            }
            if let message = responseDictionary["message"] as? String {
                return message
            }
        }

        if let responseArray = responseObject as? [[String: Any]],
           let firstErrorDictionary = responseArray.first?["error"] as? [String: Any],
           let errorMessage = firstErrorDictionary["message"] as? String {
            return errorMessage
        }

        return String(trimmedResponseBody.prefix(500))
    }

    /// Some open models (DeepSeek-R1, QwQ and friends served through Ollama)
    /// put their reasoning inline as <think>…</think>. Never speak that aloud.
    static func removingInlineThinkingTags(from text: String) -> String {
        guard text.contains("<think>") else { return text }

        var remainingText = text
        var visibleText = ""
        while let thinkStartRange = remainingText.range(of: "<think>") {
            visibleText += remainingText[..<thinkStartRange.lowerBound]
            let textAfterThinkStart = remainingText[thinkStartRange.upperBound...]
            guard let thinkEndRange = textAfterThinkStart.range(of: "</think>") else {
                // Still thinking — nothing visible yet after this point.
                return visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            remainingText = String(textAfterThinkStart[thinkEndRange.upperBound...])
        }
        visibleText += remainingText
        return visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Stream Accumulation

protocol AIStreamAccumulating: AnyObject {
    var stopReason: String? { get }
    /// Consumes one SSE `data:` payload. Returns any new visible text.
    func consumeStreamEvent(_ eventPayload: [String: Any]) throws -> String?
    /// Consumes a whole non-streaming response body.
    func consumeCompleteResponse(_ responseObject: [String: Any]) throws
    func makeAssistantTurn() -> AIAssistantTurn
}

/// Rebuilds Anthropic content blocks from `content_block_*` stream events,
/// including thinking blocks with signatures, so tool loops can replay them.
final class AnthropicStreamAccumulator: AIStreamAccumulating {
    private final class ContentBlockState {
        let blockType: String
        let startingRawBlock: [String: Any]
        var accumulatedText = ""
        var toolUseIdentifier = ""
        var toolName = ""
        var accumulatedToolInputJSON = ""
        var accumulatedThinkingText = ""
        var accumulatedThinkingSignature = ""

        init(blockType: String, startingRawBlock: [String: Any]) {
            self.blockType = blockType
            self.startingRawBlock = startingRawBlock
        }
    }

    private let providerDisplayName: String
    private var contentBlockStatesByIndex: [Int: ContentBlockState] = [:]
    private(set) var stopReason: String?

    init(providerDisplayName: String) {
        self.providerDisplayName = providerDisplayName
    }

    func consumeStreamEvent(_ eventPayload: [String: Any]) throws -> String? {
        guard let eventType = eventPayload["type"] as? String else { return nil }

        switch eventType {
        case "content_block_start":
            let blockIndex = (eventPayload["index"] as? Int) ?? contentBlockStatesByIndex.count
            let startingRawBlock = eventPayload["content_block"] as? [String: Any] ?? [:]
            let blockType = startingRawBlock["type"] as? String ?? "text"
            let blockState = ContentBlockState(blockType: blockType, startingRawBlock: startingRawBlock)
            blockState.toolUseIdentifier = startingRawBlock["id"] as? String ?? ""
            blockState.toolName = startingRawBlock["name"] as? String ?? ""
            blockState.accumulatedThinkingText = startingRawBlock["thinking"] as? String ?? ""
            blockState.accumulatedThinkingSignature = startingRawBlock["signature"] as? String ?? ""
            contentBlockStatesByIndex[blockIndex] = blockState

            if blockType == "text", let initialText = startingRawBlock["text"] as? String, !initialText.isEmpty {
                blockState.accumulatedText = initialText
                return initialText
            }
            return nil

        case "content_block_delta":
            guard let delta = eventPayload["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String else {
                return nil
            }
            let blockIndex = (eventPayload["index"] as? Int) ?? max(contentBlockStatesByIndex.count - 1, 0)
            let blockState: ContentBlockState
            if let existingBlockState = contentBlockStatesByIndex[blockIndex] {
                blockState = existingBlockState
            } else {
                blockState = ContentBlockState(blockType: deltaType == "input_json_delta" ? "tool_use" : "text", startingRawBlock: [:])
                contentBlockStatesByIndex[blockIndex] = blockState
            }

            switch deltaType {
            case "text_delta":
                let textDelta = delta["text"] as? String ?? ""
                blockState.accumulatedText += textDelta
                return textDelta
            case "input_json_delta":
                blockState.accumulatedToolInputJSON += delta["partial_json"] as? String ?? ""
            case "thinking_delta":
                blockState.accumulatedThinkingText += delta["thinking"] as? String ?? ""
            case "signature_delta":
                blockState.accumulatedThinkingSignature += delta["signature"] as? String ?? ""
            default:
                break
            }
            return nil

        case "message_delta":
            if let delta = eventPayload["delta"] as? [String: Any],
               let deltaStopReason = delta["stop_reason"] as? String {
                stopReason = deltaStopReason
            }
            return nil

        case "error":
            let errorDictionary = eventPayload["error"] as? [String: Any]
            let errorType = errorDictionary?["type"] as? String
            let errorMessage = errorDictionary?["message"] as? String ?? "The stream ended with an error."
            // Overloaded errors arrive mid-stream as events, not HTTP statuses.
            let mappedStatusCode: Int? = errorType == "overloaded_error" ? 529 : nil
            throw AIChatClientError(
                httpStatusCode: mappedStatusCode,
                providerMessage: errorMessage,
                providerDisplayName: providerDisplayName
            )

        default:
            return nil
        }
    }

    func consumeCompleteResponse(_ responseObject: [String: Any]) throws {
        if let errorDictionary = responseObject["error"] as? [String: Any] {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: errorDictionary["message"] as? String ?? "Unknown error",
                providerDisplayName: providerDisplayName
            )
        }

        stopReason = responseObject["stop_reason"] as? String
        let contentBlocks = responseObject["content"] as? [[String: Any]] ?? []
        for (blockIndex, rawContentBlock) in contentBlocks.enumerated() {
            let blockType = rawContentBlock["type"] as? String ?? "text"
            let blockState = ContentBlockState(blockType: blockType, startingRawBlock: rawContentBlock)
            blockState.accumulatedText = rawContentBlock["text"] as? String ?? ""
            blockState.toolUseIdentifier = rawContentBlock["id"] as? String ?? ""
            blockState.toolName = rawContentBlock["name"] as? String ?? ""
            blockState.accumulatedThinkingText = rawContentBlock["thinking"] as? String ?? ""
            blockState.accumulatedThinkingSignature = rawContentBlock["signature"] as? String ?? ""
            if let toolInput = rawContentBlock["input"],
               JSONSerialization.isValidJSONObject(toolInput),
               let toolInputData = try? JSONSerialization.data(withJSONObject: toolInput),
               let toolInputJSON = String(data: toolInputData, encoding: .utf8) {
                blockState.accumulatedToolInputJSON = toolInputJSON
            }
            contentBlockStatesByIndex[blockIndex] = blockState
        }
    }

    func makeAssistantTurn() -> AIAssistantTurn {
        var visibleText = ""
        var toolCalls: [AIToolCall] = []
        var replayableContentBlocks: [[String: Any]] = []

        for blockIndex in contentBlockStatesByIndex.keys.sorted() {
            guard let blockState = contentBlockStatesByIndex[blockIndex] else { continue }

            switch blockState.blockType {
            case "text":
                visibleText += blockState.accumulatedText
                if !blockState.accumulatedText.isEmpty {
                    replayableContentBlocks.append(["type": "text", "text": blockState.accumulatedText])
                }
            case "tool_use":
                let trimmedToolInputJSON = blockState.accumulatedToolInputJSON.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveToolInputJSON = trimmedToolInputJSON.isEmpty ? "{}" : trimmedToolInputJSON
                let toolCallIdentifier = blockState.toolUseIdentifier.isEmpty
                    ? "toolu_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                    : blockState.toolUseIdentifier
                toolCalls.append(AIToolCall(
                    id: toolCallIdentifier,
                    name: blockState.toolName,
                    argumentsJSONString: effectiveToolInputJSON
                ))
                var parsedToolInput: Any = [String: Any]()
                if let toolInputData = effectiveToolInputJSON.data(using: .utf8),
                   let decodedToolInput = try? JSONSerialization.jsonObject(with: toolInputData) {
                    parsedToolInput = decodedToolInput
                }
                replayableContentBlocks.append([
                    "type": "tool_use",
                    "id": toolCallIdentifier,
                    "name": blockState.toolName,
                    "input": parsedToolInput
                ])
            case "thinking":
                replayableContentBlocks.append([
                    "type": "thinking",
                    "thinking": blockState.accumulatedThinkingText,
                    "signature": blockState.accumulatedThinkingSignature
                ])
            case "redacted_thinking":
                replayableContentBlocks.append(blockState.startingRawBlock)
            default:
                // Server-side tool blocks and anything new we don't know about:
                // replay exactly what the server sent.
                if !blockState.startingRawBlock.isEmpty {
                    replayableContentBlocks.append(blockState.startingRawBlock)
                }
            }
        }

        return AIAssistantTurn(
            text: visibleText,
            toolCalls: toolCalls,
            anthropicContentBlocks: replayableContentBlocks
        )
    }
}

/// Accumulates OpenAI-style `choices[0].delta` chunks, including streamed
/// tool calls whose JSON arguments arrive in fragments.
final class OpenAIStreamAccumulator: AIStreamAccumulating {
    private final class ToolCallState {
        var toolCallIdentifier = ""
        var toolName = ""
        var accumulatedArgumentsJSON = ""
    }

    private let providerDisplayName: String
    private var accumulatedText = ""
    private var toolCallStatesByIndex: [Int: ToolCallState] = [:]
    private(set) var stopReason: String?

    init(providerDisplayName: String) {
        self.providerDisplayName = providerDisplayName
    }

    func consumeStreamEvent(_ eventPayload: [String: Any]) throws -> String? {
        if let errorDictionary = eventPayload["error"] as? [String: Any] {
            throw AIChatClientError(
                httpStatusCode: errorDictionary["code"] as? Int,
                providerMessage: errorDictionary["message"] as? String ?? "The stream ended with an error.",
                providerDisplayName: providerDisplayName
            )
        }

        guard let choices = eventPayload["choices"] as? [[String: Any]],
              let firstChoice = choices.first else {
            return nil
        }

        if let finishReason = firstChoice["finish_reason"] as? String {
            stopReason = finishReason
        }

        guard let delta = firstChoice["delta"] as? [String: Any] else { return nil }

        if let toolCallDeltas = delta["tool_calls"] as? [[String: Any]] {
            for (positionInArray, toolCallDelta) in toolCallDeltas.enumerated() {
                let toolCallIndex = (toolCallDelta["index"] as? Int) ?? positionInArray
                let toolCallState: ToolCallState
                if let existingToolCallState = toolCallStatesByIndex[toolCallIndex] {
                    toolCallState = existingToolCallState
                } else {
                    toolCallState = ToolCallState()
                    toolCallStatesByIndex[toolCallIndex] = toolCallState
                }

                if let toolCallIdentifier = toolCallDelta["id"] as? String, !toolCallIdentifier.isEmpty {
                    toolCallState.toolCallIdentifier = toolCallIdentifier
                }
                if let functionDelta = toolCallDelta["function"] as? [String: Any] {
                    if let toolName = functionDelta["name"] as? String, !toolName.isEmpty {
                        toolCallState.toolName = toolName
                    }
                    if let argumentsFragment = functionDelta["arguments"] as? String {
                        toolCallState.accumulatedArgumentsJSON += argumentsFragment
                    } else if let argumentsObject = functionDelta["arguments"],
                              JSONSerialization.isValidJSONObject(argumentsObject),
                              let argumentsData = try? JSONSerialization.data(withJSONObject: argumentsObject),
                              let argumentsJSON = String(data: argumentsData, encoding: .utf8) {
                        toolCallState.accumulatedArgumentsJSON += argumentsJSON
                    }
                }
            }
        }

        if let contentDelta = delta["content"] as? String, !contentDelta.isEmpty {
            accumulatedText += contentDelta
            return contentDelta
        }

        return nil
    }

    func consumeCompleteResponse(_ responseObject: [String: Any]) throws {
        if let errorDictionary = responseObject["error"] as? [String: Any] {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: errorDictionary["message"] as? String ?? "Unknown error",
                providerDisplayName: providerDisplayName
            )
        }

        guard let choices = responseObject["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any] else {
            return
        }

        stopReason = firstChoice["finish_reason"] as? String

        if let contentString = message["content"] as? String {
            accumulatedText = contentString
        } else if let contentParts = message["content"] as? [[String: Any]] {
            accumulatedText = contentParts.compactMap { $0["text"] as? String }.joined()
        }

        let toolCalls = message["tool_calls"] as? [[String: Any]] ?? []
        for (toolCallIndex, rawToolCall) in toolCalls.enumerated() {
            let toolCallState = ToolCallState()
            toolCallState.toolCallIdentifier = rawToolCall["id"] as? String ?? ""
            let functionObject = rawToolCall["function"] as? [String: Any] ?? [:]
            toolCallState.toolName = functionObject["name"] as? String ?? ""
            if let argumentsString = functionObject["arguments"] as? String {
                toolCallState.accumulatedArgumentsJSON = argumentsString
            } else if let argumentsObject = functionObject["arguments"],
                      JSONSerialization.isValidJSONObject(argumentsObject),
                      let argumentsData = try? JSONSerialization.data(withJSONObject: argumentsObject),
                      let argumentsJSON = String(data: argumentsData, encoding: .utf8) {
                toolCallState.accumulatedArgumentsJSON = argumentsJSON
            }
            toolCallStatesByIndex[toolCallIndex] = toolCallState
        }
    }

    func makeAssistantTurn() -> AIAssistantTurn {
        let toolCalls: [AIToolCall] = toolCallStatesByIndex.keys.sorted().compactMap { toolCallIndex in
            guard let toolCallState = toolCallStatesByIndex[toolCallIndex],
                  !toolCallState.toolName.isEmpty else {
                return nil
            }
            let toolCallIdentifier = toolCallState.toolCallIdentifier.isEmpty
                ? "call_\(toolCallIndex)_\(UUID().uuidString.prefix(8))"
                : toolCallState.toolCallIdentifier
            return AIToolCall(
                id: toolCallIdentifier,
                name: toolCallState.toolName,
                argumentsJSONString: toolCallState.accumulatedArgumentsJSON
            )
        }

        return AIAssistantTurn(text: accumulatedText, toolCalls: toolCalls, anthropicContentBlocks: nil)
    }
}

// MARK: - Wire Formats

nonisolated enum AnthropicMessagesWireFormat {
    static func makeRequestBody(
        chatRequest: AIChatRequest,
        model: String,
        reasoningEffort: String?
    ) -> [String: Any] {
        var requestBody: [String: Any] = [
            "model": model,
            "max_tokens": chatRequest.maxOutputTokens,
            "stream": true,
            "messages": makeMessages(from: chatRequest.messages)
        ]

        if !chatRequest.systemPrompt.isEmpty {
            requestBody["system"] = chatRequest.systemPrompt
        }

        if !chatRequest.tools.isEmpty {
            requestBody["tools"] = chatRequest.tools.map { toolDefinition -> [String: Any] in
                [
                    "name": toolDefinition.name,
                    "description": toolDefinition.description,
                    "input_schema": toolDefinition.inputSchema
                ]
            }
        }

        if let reasoningEffort {
            requestBody["output_config"] = ["effort": reasoningEffort]
        }

        return requestBody
    }

    static func makeMessages(from conversationMessages: [AIConversationMessage]) -> [[String: Any]] {
        var wireMessages: [[String: Any]] = []

        for conversationMessage in conversationMessages {
            switch conversationMessage {
            case .user(let contentParts):
                appendContentBlocks(makeUserContentBlocks(from: contentParts), role: "user", to: &wireMessages)
            case .assistant(let assistantTurn):
                appendContentBlocks(makeAssistantContentBlocks(from: assistantTurn), role: "assistant", to: &wireMessages)
            case .toolResults(let toolResults):
                let toolResultBlocks = toolResults.map { makeToolResultBlock(from: $0) }
                appendContentBlocks(toolResultBlocks, role: "user", to: &wireMessages)
            }
        }

        return wireMessages
    }

    /// Anthropic needs user/assistant turns to alternate, so consecutive
    /// same-role entries are merged into one message.
    private static func appendContentBlocks(_ contentBlocks: [[String: Any]], role: String, to wireMessages: inout [[String: Any]]) {
        let nonEmptyContentBlocks = contentBlocks.isEmpty ? [["type": "text", "text": "(empty)"]] : contentBlocks

        if let lastWireMessage = wireMessages.last,
           lastWireMessage["role"] as? String == role,
           let existingContentBlocks = lastWireMessage["content"] as? [[String: Any]] {
            wireMessages[wireMessages.count - 1]["content"] = existingContentBlocks + nonEmptyContentBlocks
            return
        }

        wireMessages.append(["role": role, "content": nonEmptyContentBlocks])
    }

    private static func makeImageBlock(from imageAttachment: AIImageAttachment) -> [String: Any] {
        [
            "type": "image",
            "source": [
                "type": "base64",
                "media_type": imageAttachment.mediaType,
                "data": imageAttachment.imageData.base64EncodedString()
            ]
        ]
    }

    private static func makeUserContentBlocks(from contentParts: [AIContentPart]) -> [[String: Any]] {
        var contentBlocks: [[String: Any]] = []
        for contentPart in contentParts {
            switch contentPart {
            case .text(let text):
                if !text.isEmpty {
                    contentBlocks.append(["type": "text", "text": text])
                }
            case .image(let imageAttachment):
                contentBlocks.append(makeImageBlock(from: imageAttachment))
                if let imageLabel = imageAttachment.label, !imageLabel.isEmpty {
                    contentBlocks.append(["type": "text", "text": imageLabel])
                }
            }
        }
        return contentBlocks
    }

    private static func makeAssistantContentBlocks(from assistantTurn: AIAssistantTurn) -> [[String: Any]] {
        if let anthropicContentBlocks = assistantTurn.anthropicContentBlocks, !anthropicContentBlocks.isEmpty {
            return anthropicContentBlocks
        }

        var contentBlocks: [[String: Any]] = []
        if !assistantTurn.text.isEmpty {
            contentBlocks.append(["type": "text", "text": assistantTurn.text])
        }
        for toolCall in assistantTurn.toolCalls {
            contentBlocks.append([
                "type": "tool_use",
                "id": toolCall.id,
                "name": toolCall.name,
                "input": toolCall.argumentsDictionary
            ])
        }
        return contentBlocks
    }

    private static func makeToolResultBlock(from toolResult: AIToolResult) -> [String: Any] {
        var resultContentBlocks: [[String: Any]] = []
        let resultText = toolResult.resultText.isEmpty ? "(no output)" : toolResult.resultText
        resultContentBlocks.append(["type": "text", "text": resultText])
        for resultImage in toolResult.resultImages {
            resultContentBlocks.append(makeImageBlock(from: resultImage))
        }

        var toolResultBlock: [String: Any] = [
            "type": "tool_result",
            "tool_use_id": toolResult.toolCallID,
            "content": resultContentBlocks
        ]
        if toolResult.isError {
            toolResultBlock["is_error"] = true
        }
        return toolResultBlock
    }
}

nonisolated enum OpenAIChatCompletionsWireFormat {
    static func makeRequestBody(
        chatRequest: AIChatRequest,
        model: String,
        shouldUseMaxCompletionTokensParameter: Bool
    ) -> [String: Any] {
        var requestBody: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": makeMessages(systemPrompt: chatRequest.systemPrompt, conversationMessages: chatRequest.messages)
        ]

        let tokenLimitParameterName = shouldUseMaxCompletionTokensParameter ? "max_completion_tokens" : "max_tokens"
        requestBody[tokenLimitParameterName] = chatRequest.maxOutputTokens

        if !chatRequest.tools.isEmpty {
            requestBody["tools"] = chatRequest.tools.map { toolDefinition -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": toolDefinition.name,
                        "description": toolDefinition.description,
                        "parameters": toolDefinition.inputSchema
                    ] as [String: Any]
                ]
            }
        }

        return requestBody
    }

    static func makeMessages(systemPrompt: String, conversationMessages: [AIConversationMessage]) -> [[String: Any]] {
        var wireMessages: [[String: Any]] = []

        if !systemPrompt.isEmpty {
            wireMessages.append(["role": "system", "content": systemPrompt])
        }

        for conversationMessage in conversationMessages {
            switch conversationMessage {
            case .user(let contentParts):
                wireMessages.append(["role": "user", "content": makeUserContent(from: contentParts)])

            case .assistant(let assistantTurn):
                var assistantMessage: [String: Any] = ["role": "assistant"]
                if assistantTurn.text.isEmpty && !assistantTurn.toolCalls.isEmpty {
                    assistantMessage["content"] = NSNull()
                } else {
                    assistantMessage["content"] = assistantTurn.text
                }
                if !assistantTurn.toolCalls.isEmpty {
                    assistantMessage["tool_calls"] = assistantTurn.toolCalls.map { toolCall -> [String: Any] in
                        let argumentsJSON = toolCall.argumentsJSONString.trimmingCharacters(in: .whitespacesAndNewlines)
                        return [
                            "id": toolCall.id,
                            "type": "function",
                            "function": [
                                "name": toolCall.name,
                                "arguments": argumentsJSON.isEmpty ? "{}" : argumentsJSON
                            ]
                        ]
                    }
                }
                wireMessages.append(assistantMessage)

            case .toolResults(let toolResults):
                var imagesReturnedByTools: [AIImageAttachment] = []
                for toolResult in toolResults {
                    let resultText = toolResult.resultText.isEmpty ? "(no output)" : toolResult.resultText
                    wireMessages.append([
                        "role": "tool",
                        "tool_call_id": toolResult.toolCallID,
                        "content": toolResult.isError ? "ERROR: \(resultText)" : resultText
                    ])
                    imagesReturnedByTools.append(contentsOf: toolResult.resultImages)
                }

                // The `tool` role only carries text on most OpenAI-compatible
                // servers, so screenshots from tools ride along in a user turn.
                if !imagesReturnedByTools.isEmpty {
                    var imageContentParts: [AIContentPart] = [.text("Images returned by the tool calls above:")]
                    imageContentParts.append(contentsOf: imagesReturnedByTools.map { AIContentPart.image($0) })
                    wireMessages.append(["role": "user", "content": makeUserContent(from: imageContentParts)])
                }
            }
        }

        return wireMessages
    }

    /// Plain text-only turns are sent as a string because some local servers
    /// (older Ollama / llama.cpp builds) only accept string content.
    private static func makeUserContent(from contentParts: [AIContentPart]) -> Any {
        let containsImages = contentParts.contains { contentPart in
            if case .image = contentPart { return true }
            return false
        }

        if !containsImages {
            let combinedText = contentParts.compactMap { contentPart -> String? in
                if case .text(let text) = contentPart { return text }
                return nil
            }.joined(separator: "\n\n")
            return combinedText.isEmpty ? "(empty)" : combinedText
        }

        var contentArray: [[String: Any]] = []
        for contentPart in contentParts {
            switch contentPart {
            case .text(let text):
                if !text.isEmpty {
                    contentArray.append(["type": "text", "text": text])
                }
            case .image(let imageAttachment):
                if let imageLabel = imageAttachment.label, !imageLabel.isEmpty {
                    contentArray.append(["type": "text", "text": imageLabel])
                }
                contentArray.append([
                    "type": "image_url",
                    "image_url": [
                        "url": "data:\(imageAttachment.mediaType);base64,\(imageAttachment.imageData.base64EncodedString())"
                    ]
                ])
            }
        }
        return contentArray
    }
}
