//
//  AIProviderCatalog.swift
//  leanring-buddy
//
//  The list of AI providers Clicky knows how to talk to out of the box.
//  Each preset only fills in sensible defaults (base URL, wire format,
//  starter model names). Every value can be overridden in Settings, and the
//  "Custom" presets accept any OpenAI- or Anthropic-compatible server.
//

import Foundation

nonisolated struct AIProviderPreset: Identifiable, Equatable {
    let id: String
    let displayName: String
    let wireProtocol: AIWireProtocol
    let defaultBaseURL: String
    /// Path appended to the base URL for chat requests.
    let chatPath: String
    /// Path appended to the base URL to list models, or nil if unsupported.
    let modelsPath: String?
    let requiresAPIKey: Bool
    /// Some local servers don't take a key at all; hide the field for them.
    let acceptsAPIKey: Bool
    let defaultVoiceModel: String
    let defaultAgentModel: String
    let suggestedModels: [String]
    let apiKeyHelpURL: String?
    let setupNote: String?

    /// Keychain account used to store this provider's API key, so switching
    /// providers back and forth doesn't lose keys.
    var keychainAccount: String {
        "ai.\(id)"
    }

    static func == (leftPreset: AIProviderPreset, rightPreset: AIProviderPreset) -> Bool {
        leftPreset.id == rightPreset.id
    }
}

nonisolated enum AIProviderCatalog {
    static let anthropicPresetID = "anthropic"
    static let clickyWorkerPresetID = "clickyWorker"

    static let allPresets: [AIProviderPreset] = [
        AIProviderPreset(
            id: "anthropic",
            displayName: "Claude (Anthropic)",
            wireProtocol: .anthropicMessages,
            defaultBaseURL: "https://api.anthropic.com/v1",
            chatPath: "/messages",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "claude-sonnet-5-5",
            defaultAgentModel: "claude-opus-5-5",
            suggestedModels: ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"],
            apiKeyHelpURL: "https://platform.claude.com/",
            setupNote: "Create an API key in the Claude Console. Sonnet is a good balance of speed and smarts for voice; Haiku is fastest."
        ),
        AIProviderPreset(
            id: "openai",
            displayName: "OpenAI",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://api.openai.com/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "gpt-6.2-sol",
            defaultAgentModel: "gpt-6.2-astra",
            suggestedModels: ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna"],
            apiKeyHelpURL: "https://platform.openai.com/api-keys",
            setupNote: nil
        ),
        AIProviderPreset(
            id: "gemini",
            displayName: "Google Gemini",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "gemini-3.8-flash",
            defaultAgentModel: "gemini-4-hydrogen",
            suggestedModels: ["gemini-4-hydrogen", "gemini-3.8-flash"],
            apiKeyHelpURL: "https://aistudio.google.com/apikey",
            setupNote: "Uses Gemini's OpenAI-compatible endpoint."
        ),
        AIProviderPreset(
            id: "openrouter",
            displayName: "OpenRouter (hundreds of models)",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://openrouter.ai/api/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "openrouter/auto",
            defaultAgentModel: "openrouter/auto",
            suggestedModels: ["openrouter/auto"],
            apiKeyHelpURL: "https://openrouter.ai/keys",
            setupNote: "Press \"Fetch models\" to pick any model OpenRouter offers. Pick one that supports images so Clicky can see your screen."
        ),
        AIProviderPreset(
            id: "xai",
            displayName: "xAI Grok",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://api.x.ai/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: "https://console.x.ai/",
            setupNote: "Press \"Fetch models\" and pick a vision-capable model."
        ),
        AIProviderPreset(
            id: "groq",
            displayName: "Groq",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://api.groq.com/openai/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: "https://console.groq.com/keys",
            setupNote: "Press \"Fetch models\" and pick a vision-capable model."
        ),
        AIProviderPreset(
            id: "mistral",
            displayName: "Mistral",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "https://api.mistral.ai/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: true,
            acceptsAPIKey: true,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: "https://console.mistral.ai/api-keys",
            setupNote: "Press \"Fetch models\" and pick a vision-capable model."
        ),
        AIProviderPreset(
            id: "ollama",
            displayName: "Ollama (local, free)",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "http://localhost:11434/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: false,
            acceptsAPIKey: false,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: "https://ollama.com/download",
            setupNote: "Runs on your Mac. Install Ollama, pull a vision model (for example a Qwen-VL or Llama vision model), then press \"Fetch models\"."
        ),
        AIProviderPreset(
            id: "lmstudio",
            displayName: "LM Studio (local, free)",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "http://localhost:1234/v1",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: false,
            acceptsAPIKey: false,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: "https://lmstudio.ai/",
            setupNote: "Start LM Studio's local server with a vision model loaded, then press \"Fetch models\"."
        ),
        AIProviderPreset(
            id: "clickyWorker",
            displayName: "Clicky Worker proxy (Claude via your Cloudflare Worker)",
            wireProtocol: .anthropicMessages,
            defaultBaseURL: "",
            chatPath: "/chat",
            modelsPath: nil,
            requiresAPIKey: false,
            acceptsAPIKey: false,
            defaultVoiceModel: "claude-sonnet-5-5",
            defaultAgentModel: "claude-opus-5-5",
            suggestedModels: ["claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"],
            apiKeyHelpURL: nil,
            setupNote: "Uses the Cloudflare Worker from the worker/ folder, which holds your Anthropic key. Set the Worker URL (and optional access token) under Settings → Clicky Worker."
        ),
        AIProviderPreset(
            id: "customOpenAI",
            displayName: "Custom (OpenAI-compatible URL)",
            wireProtocol: .openAIChatCompletions,
            defaultBaseURL: "",
            chatPath: "/chat/completions",
            modelsPath: "/models",
            requiresAPIKey: false,
            acceptsAPIKey: true,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: nil,
            setupNote: "Any server that speaks the OpenAI Chat Completions API (vLLM, Together, Fireworks, DeepSeek, Azure-style gateways, LiteLLM, and so on). Enter the base URL ending in /v1."
        ),
        AIProviderPreset(
            id: "customAnthropic",
            displayName: "Custom (Anthropic-compatible URL)",
            wireProtocol: .anthropicMessages,
            defaultBaseURL: "",
            chatPath: "/messages",
            modelsPath: "/models",
            requiresAPIKey: false,
            acceptsAPIKey: true,
            defaultVoiceModel: "",
            defaultAgentModel: "",
            suggestedModels: [],
            apiKeyHelpURL: nil,
            setupNote: "Any server that speaks the Anthropic Messages API. Enter the base URL ending in /v1."
        )
    ]

    static func preset(withID presetID: String) -> AIProviderPreset {
        allPresets.first(where: { $0.id == presetID }) ?? allPresets[0]
    }

    /// Joins a base URL and a path without doubling or dropping slashes.
    static func joinURL(baseURLString: String, path: String) -> URL? {
        var trimmedBaseURLString = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBaseURLString.hasSuffix("/") {
            trimmedBaseURLString.removeLast()
        }
        guard !trimmedBaseURLString.isEmpty else { return nil }
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        return URL(string: trimmedBaseURLString + normalizedPath)
    }

    /// Builds a ready-to-use endpoint configuration from user settings.
    /// Throws a readable error when something required is missing so the
    /// UI can tell the user exactly what to fill in.
    static func makeEndpointConfiguration(
        presetID: String,
        baseURLOverride: String,
        model: String,
        apiKey: String?,
        reasoningEffort: String?,
        clickyWorkerAccessToken: String?
    ) throws -> AIEndpointConfiguration {
        let preset = preset(withID: presetID)

        let trimmedBaseURLOverride = baseURLOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseURLString = trimmedBaseURLOverride.isEmpty ? preset.defaultBaseURL : trimmedBaseURLOverride

        guard let chatURL = joinURL(baseURLString: effectiveBaseURLString, path: preset.chatPath) else {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: "No base URL is set. Open Clicky Settings → AI Models and enter the server URL.",
                providerDisplayName: preset.displayName
            )
        }

        let modelsURL = preset.modelsPath.flatMap { joinURL(baseURLString: effectiveBaseURLString, path: $0) }

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: "No model is selected. Open Clicky Settings → AI Models and pick a model (\"Fetch models\" lists what's available).",
                providerDisplayName: preset.displayName
            )
        }

        let trimmedAPIKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyAPIKey = (trimmedAPIKey?.isEmpty ?? true) ? nil : trimmedAPIKey
        if preset.requiresAPIKey && nonEmptyAPIKey == nil {
            throw AIChatClientError(
                httpStatusCode: nil,
                providerMessage: "No API key is saved. Open Clicky Settings → AI Models and paste your \(preset.displayName) key.",
                providerDisplayName: preset.displayName
            )
        }

        var extraHeaders: [String: String] = [:]
        if preset.id == "openrouter" {
            // OpenRouter uses these optional headers for attribution on its dashboard.
            extraHeaders["HTTP-Referer"] = "https://github.com/farzaa/clicky"
            extraHeaders["X-Title"] = "Clicky"
        }
        if preset.id == clickyWorkerPresetID,
           let clickyWorkerAccessToken,
           !clickyWorkerAccessToken.isEmpty {
            extraHeaders["X-Clicky-Token"] = clickyWorkerAccessToken
        }

        let isOfficialOpenAIHost = chatURL.host?.lowercased().hasSuffix("api.openai.com") ?? false

        // Effort only applies to Claude models on the Anthropic wire format.
        var effectiveReasoningEffort: String? = nil
        if preset.wireProtocol == .anthropicMessages,
           let reasoningEffort,
           ["low", "medium", "high"].contains(reasoningEffort),
           trimmedModel.lowercased().hasPrefix("claude") {
            effectiveReasoningEffort = reasoningEffort
        }

        return AIEndpointConfiguration(
            providerDisplayName: preset.displayName,
            wireProtocol: preset.wireProtocol,
            chatURL: chatURL,
            modelsURL: modelsURL,
            apiKey: nonEmptyAPIKey,
            model: trimmedModel,
            reasoningEffort: effectiveReasoningEffort,
            extraHeaders: extraHeaders,
            usesMaxCompletionTokensParameter: isOfficialOpenAIHost
        )
    }
}
