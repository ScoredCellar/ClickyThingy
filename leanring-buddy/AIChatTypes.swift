//
//  AIChatTypes.swift
//  leanring-buddy
//
//  Provider-neutral types for talking to any chat model. Everything in the
//  app (voice replies, walkthroughs, agents, dictation cleanup) builds an
//  AIChatRequest out of these types, and AIChatClient translates them into
//  whichever wire format the configured provider speaks (Anthropic Messages
//  or OpenAI-compatible Chat Completions).
//

import Foundation

/// The two HTTP dialects that virtually every hosted or local model speaks.
/// Anthropic Messages covers Claude (direct or via the Clicky Worker proxy).
/// OpenAI Chat Completions covers OpenAI, Gemini, OpenRouter, Groq, xAI,
/// Mistral, Ollama, LM Studio and most self-hosted servers.
nonisolated enum AIWireProtocol: String, Codable, CaseIterable {
    case anthropicMessages
    case openAIChatCompletions

    var displayName: String {
        switch self {
        case .anthropicMessages:
            return "Anthropic Messages API"
        case .openAIChatCompletions:
            return "OpenAI-compatible Chat Completions"
        }
    }
}

/// Everything AIChatClient needs to reach one specific model.
nonisolated struct AIEndpointConfiguration {
    var providerDisplayName: String
    var wireProtocol: AIWireProtocol
    var chatURL: URL
    var modelsURL: URL?
    var apiKey: String?
    var model: String
    /// Anthropic-only `output_config.effort` value ("low", "medium", "high").
    /// Nil means "let the model use its default". Ignored for OpenAI-style providers.
    var reasoningEffort: String?
    var extraHeaders: [String: String]
    /// Newer OpenAI models reject `max_tokens` and require `max_completion_tokens`.
    /// Most other OpenAI-compatible servers only understand `max_tokens`.
    var usesMaxCompletionTokensParameter: Bool
}

nonisolated struct AIImageAttachment {
    let imageData: Data
    let mediaType: String
    /// Optional caption sent right after the image, e.g. "screen 1 of 2 (1280x800 pixels)".
    let label: String?

    /// Detects PNG vs JPEG from the file signature. Screen captures are JPEG,
    /// but pasted or dropped images are often PNG, and providers reject a
    /// declared media type that doesn't match the bytes.
    static func detectImageMediaType(for imageData: Data) -> String {
        let firstBytes = [UInt8](imageData.prefix(12))
        if firstBytes.count >= 4 && firstBytes[0] == 0x89 && firstBytes[1] == 0x50 && firstBytes[2] == 0x4E && firstBytes[3] == 0x47 {
            return "image/png"
        }
        if firstBytes.count >= 3 && firstBytes[0] == 0x47 && firstBytes[1] == 0x49 && firstBytes[2] == 0x46 {
            return "image/gif"
        }
        if firstBytes.count >= 12 && firstBytes[0] == 0x52 && firstBytes[1] == 0x49 && firstBytes[2] == 0x46 && firstBytes[3] == 0x46
            && firstBytes[8] == 0x57 && firstBytes[9] == 0x45 && firstBytes[10] == 0x42 && firstBytes[11] == 0x50 {
            return "image/webp"
        }
        return "image/jpeg"
    }

    static func makeAttachment(imageData: Data, label: String?) -> AIImageAttachment {
        AIImageAttachment(
            imageData: imageData,
            mediaType: detectImageMediaType(for: imageData),
            label: label
        )
    }
}

nonisolated enum AIContentPart {
    case text(String)
    case image(AIImageAttachment)
}

nonisolated struct AIToolDefinition {
    let name: String
    let description: String
    /// JSON Schema object describing the tool's arguments.
    let inputSchema: [String: Any]
}

nonisolated struct AIToolCall {
    let id: String
    let name: String
    let argumentsJSONString: String

    /// The tool arguments decoded into a dictionary. Models occasionally send
    /// an empty string for tools with no arguments, which decodes to [:].
    var argumentsDictionary: [String: Any] {
        let trimmedArguments = argumentsJSONString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArguments.isEmpty,
              let argumentsData = trimmedArguments.data(using: .utf8),
              let decodedArguments = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any] else {
            return [:]
        }
        return decodedArguments
    }

    func stringArgument(_ argumentName: String) -> String? {
        argumentsDictionary[argumentName] as? String
    }

    func numberArgument(_ argumentName: String) -> Double? {
        if let numberValue = argumentsDictionary[argumentName] as? NSNumber {
            return numberValue.doubleValue
        }
        if let stringValue = argumentsDictionary[argumentName] as? String {
            return Double(stringValue)
        }
        return nil
    }

    func boolArgument(_ argumentName: String) -> Bool? {
        if let boolValue = argumentsDictionary[argumentName] as? Bool {
            return boolValue
        }
        if let numberValue = argumentsDictionary[argumentName] as? NSNumber {
            return numberValue.boolValue
        }
        if let stringValue = argumentsDictionary[argumentName] as? String {
            return ["true", "yes", "1"].contains(stringValue.lowercased())
        }
        return nil
    }
}

nonisolated struct AIToolResult {
    let toolCallID: String
    let toolName: String
    let resultText: String
    let resultImages: [AIImageAttachment]
    let isError: Bool

    init(toolCallID: String, toolName: String, resultText: String, resultImages: [AIImageAttachment] = [], isError: Bool = false) {
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.resultText = resultText
        self.resultImages = resultImages
        self.isError = isError
    }
}

nonisolated struct AIAssistantTurn {
    var text: String
    var toolCalls: [AIToolCall]
    /// The exact content blocks Anthropic streamed back, including thinking
    /// blocks and their signatures. Anthropic requires these to be replayed
    /// verbatim in tool-use loops, so we keep them instead of rebuilding.
    var anthropicContentBlocks: [[String: Any]]?

    init(text: String, toolCalls: [AIToolCall] = [], anthropicContentBlocks: [[String: Any]]? = nil) {
        self.text = text
        self.toolCalls = toolCalls
        self.anthropicContentBlocks = anthropicContentBlocks
    }
}

nonisolated enum AIConversationMessage {
    case user([AIContentPart])
    case assistant(AIAssistantTurn)
    case toolResults([AIToolResult])

    static func userText(_ text: String) -> AIConversationMessage {
        .user([.text(text)])
    }

    static func assistantText(_ text: String) -> AIConversationMessage {
        .assistant(AIAssistantTurn(text: text))
    }
}

nonisolated struct AIChatRequest {
    var systemPrompt: String
    var messages: [AIConversationMessage]
    var tools: [AIToolDefinition]
    var maxOutputTokens: Int

    init(systemPrompt: String, messages: [AIConversationMessage], tools: [AIToolDefinition] = [], maxOutputTokens: Int = 4096) {
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.tools = tools
        self.maxOutputTokens = maxOutputTokens
    }
}

nonisolated struct AIChatResult {
    let assistantTurn: AIAssistantTurn
    let stopReason: String?
    let durationSeconds: TimeInterval
}

nonisolated struct AIChatClientError: LocalizedError {
    let httpStatusCode: Int?
    let providerMessage: String
    let providerDisplayName: String

    var errorDescription: String? {
        let trimmedProviderMessage = String(providerMessage.prefix(400))
        guard let httpStatusCode else {
            return "\(providerDisplayName): \(trimmedProviderMessage)"
        }
        switch httpStatusCode {
        case 401, 403:
            return "\(providerDisplayName) rejected the API key (HTTP \(httpStatusCode)). Check the key in Clicky Settings → AI Models. \(trimmedProviderMessage)"
        case 404:
            return "\(providerDisplayName) couldn't find that model or URL (HTTP 404). Check the model name and base URL. \(trimmedProviderMessage)"
        case 429:
            return "\(providerDisplayName) is rate limiting you or you're out of credits (HTTP 429). \(trimmedProviderMessage)"
        case 529, 503, 502:
            return "\(providerDisplayName) is overloaded right now (HTTP \(httpStatusCode)). Try again in a moment."
        default:
            return "\(providerDisplayName) error (HTTP \(httpStatusCode)): \(trimmedProviderMessage)"
        }
    }

    /// True when Anthropic rejected the optional `output_config.effort`
    /// parameter, which older Claude models and some proxies don't accept.
    var looksLikeUnsupportedReasoningEffortParameter: Bool {
        guard httpStatusCode == 400 else { return false }
        let lowercasedMessage = providerMessage.lowercased()
        return lowercasedMessage.contains("output_config") || lowercasedMessage.contains("effort")
    }

    /// True when an OpenAI-compatible server rejected the token-limit parameter name.
    var looksLikeUnsupportedTokenLimitParameter: Bool {
        guard httpStatusCode == 400 else { return false }
        let lowercasedMessage = providerMessage.lowercased()
        return lowercasedMessage.contains("max_tokens") || lowercasedMessage.contains("max_completion_tokens")
    }
}
