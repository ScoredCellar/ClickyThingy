//
//  ClickySettings.swift
//  leanring-buddy
//
//  Every user-configurable option in one observable object, persisted to
//  UserDefaults (secrets live in KeychainStore instead). Views bind to
//  ClickySettings.shared directly; services read it at the moment they
//  need a value, so changes take effect on the very next request.
//

import Combine
import Foundation

enum SpeechOutputProviderKind: String, CaseIterable, Identifiable {
    case systemVoice
    case elevenLabs
    case openAICompatible
    case clickyWorker
    case off

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .systemVoice: return "Mac built-in voices (free, offline)"
        case .elevenLabs: return "ElevenLabs"
        case .openAICompatible: return "OpenAI (or compatible) speech"
        case .clickyWorker: return "ElevenLabs via Clicky Worker"
        case .off: return "Off (text only)"
        }
    }
}

enum SpeechInputProviderKind: String, CaseIterable, Identifiable {
    case appleSpeech
    case assemblyAI
    case openAICompatible
    case clickyWorker

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleSpeech: return "Apple Speech (free, on-device)"
        case .assemblyAI: return "AssemblyAI streaming"
        case .openAICompatible: return "OpenAI (or compatible, e.g. Groq Whisper)"
        case .clickyWorker: return "AssemblyAI via Clicky Worker"
        }
    }
}

/// How agents get permission before doing something with side effects.
enum ToolApprovalPolicy: String, CaseIterable, Identifiable {
    case askEveryTime
    case alwaysAllow
    case neverAllow

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .askEveryTime: return "Ask every time"
        case .alwaysAllow: return "Always allow"
        case .neverAllow: return "Never allow"
        }
    }
}

enum ReasoningEffortOption: String, CaseIterable, Identifiable {
    case providerDefault = "default"
    case low
    case medium
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .providerDefault: return "Model default"
        case .low: return "Low (fastest)"
        case .medium: return "Medium"
        case .high: return "High (deepest)"
        }
    }
}

@MainActor
final class ClickySettings: ObservableObject {
    static let shared = ClickySettings()

    private static let keyPrefix = "clicky.settings."
    private let userDefaults = UserDefaults.standard

    // MARK: - Persistence Helpers

    private static func storedString(_ key: String, defaultValue: String) -> String {
        UserDefaults.standard.string(forKey: keyPrefix + key) ?? defaultValue
    }

    private static func storedBool(_ key: String, defaultValue: Bool) -> Bool {
        guard UserDefaults.standard.object(forKey: keyPrefix + key) != nil else { return defaultValue }
        return UserDefaults.standard.bool(forKey: keyPrefix + key)
    }

    private static func storedDouble(_ key: String, defaultValue: Double) -> Double {
        guard UserDefaults.standard.object(forKey: keyPrefix + key) != nil else { return defaultValue }
        return UserDefaults.standard.double(forKey: keyPrefix + key)
    }

    private static func storedInteger(_ key: String, defaultValue: Int) -> Int {
        guard UserDefaults.standard.object(forKey: keyPrefix + key) != nil else { return defaultValue }
        return UserDefaults.standard.integer(forKey: keyPrefix + key)
    }

    private static func storedStringArray(_ key: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: keyPrefix + key) ?? []
    }

    private func persist(_ value: Any, forKey key: String) {
        userDefaults.set(value, forKey: Self.keyPrefix + key)
    }

    // MARK: - Voice Assistant Model

    @Published var voiceProviderPresetID: String = storedString("voiceProviderPresetID", defaultValue: AIProviderCatalog.anthropicPresetID) {
        didSet { persist(voiceProviderPresetID, forKey: "voiceProviderPresetID") }
    }
    /// Empty means "use the preset's default base URL".
    @Published var voiceBaseURLOverride: String = storedString("voiceBaseURLOverride", defaultValue: "") {
        didSet { persist(voiceBaseURLOverride, forKey: "voiceBaseURLOverride") }
    }
    @Published var voiceModel: String = storedString("voiceModel", defaultValue: "claude-sonnet-5-5") {
        didSet { persist(voiceModel, forKey: "voiceModel") }
    }
    /// Voice replies want to start fast, so the default asks Claude for low effort.
    @Published var voiceReasoningEffort: String = storedString("voiceReasoningEffort", defaultValue: ReasoningEffortOption.low.rawValue) {
        didSet { persist(voiceReasoningEffort, forKey: "voiceReasoningEffort") }
    }
    /// Optional model used when a question needs more depth ("explain in detail",
    /// walkthrough planning). Empty means always use `voiceModel`.
    @Published var voiceDeepModel: String = storedString("voiceDeepModel", defaultValue: "") {
        didSet { persist(voiceDeepModel, forKey: "voiceDeepModel") }
    }

    // MARK: - Agent Model

    @Published var agentUsesVoiceProvider: Bool = storedBool("agentUsesVoiceProvider", defaultValue: true) {
        didSet { persist(agentUsesVoiceProvider, forKey: "agentUsesVoiceProvider") }
    }
    @Published var agentProviderPresetID: String = storedString("agentProviderPresetID", defaultValue: AIProviderCatalog.anthropicPresetID) {
        didSet { persist(agentProviderPresetID, forKey: "agentProviderPresetID") }
    }
    @Published var agentBaseURLOverride: String = storedString("agentBaseURLOverride", defaultValue: "") {
        didSet { persist(agentBaseURLOverride, forKey: "agentBaseURLOverride") }
    }
    @Published var agentModel: String = storedString("agentModel", defaultValue: "claude-opus-5-5") {
        didSet { persist(agentModel, forKey: "agentModel") }
    }
    @Published var agentReasoningEffort: String = storedString("agentReasoningEffort", defaultValue: ReasoningEffortOption.providerDefault.rawValue) {
        didSet { persist(agentReasoningEffort, forKey: "agentReasoningEffort") }
    }

    // MARK: - Clicky Worker (optional Cloudflare proxy)

    @Published var clickyWorkerBaseURL: String = storedString("clickyWorkerBaseURL", defaultValue: "") {
        didSet { persist(clickyWorkerBaseURL, forKey: "clickyWorkerBaseURL") }
    }

    // MARK: - Voice Output

    @Published var speechOutputProvider: String = storedString("speechOutputProvider", defaultValue: SpeechOutputProviderKind.systemVoice.rawValue) {
        didSet { persist(speechOutputProvider, forKey: "speechOutputProvider") }
    }
    @Published var elevenLabsVoiceID: String = storedString("elevenLabsVoiceID", defaultValue: "") {
        didSet { persist(elevenLabsVoiceID, forKey: "elevenLabsVoiceID") }
    }
    @Published var elevenLabsModelID: String = storedString("elevenLabsModelID", defaultValue: "eleven_flash_v2_5") {
        didSet { persist(elevenLabsModelID, forKey: "elevenLabsModelID") }
    }
    @Published var openAISpeechBaseURL: String = storedString("openAISpeechBaseURL", defaultValue: "https://api.openai.com/v1") {
        didSet { persist(openAISpeechBaseURL, forKey: "openAISpeechBaseURL") }
    }
    @Published var openAISpeechModel: String = storedString("openAISpeechModel", defaultValue: "gpt-4o-mini-tts") {
        didSet { persist(openAISpeechModel, forKey: "openAISpeechModel") }
    }
    @Published var openAISpeechVoice: String = storedString("openAISpeechVoice", defaultValue: "marin") {
        didSet { persist(openAISpeechVoice, forKey: "openAISpeechVoice") }
    }
    /// AVSpeechSynthesisVoice identifier. Empty means "best voice for the language".
    @Published var systemVoiceIdentifier: String = storedString("systemVoiceIdentifier", defaultValue: "") {
        didSet { persist(systemVoiceIdentifier, forKey: "systemVoiceIdentifier") }
    }
    /// 0.5x – 1.5x playback speed, like HeyClicky's voice speed control.
    @Published var speechPlaybackRate: Double = storedDouble("speechPlaybackRate", defaultValue: 1.0) {
        didSet { persist(speechPlaybackRate, forKey: "speechPlaybackRate") }
    }

    // MARK: - Voice Input

    @Published var speechInputProvider: String = storedString("speechInputProvider", defaultValue: SpeechInputProviderKind.appleSpeech.rawValue) {
        didSet { persist(speechInputProvider, forKey: "speechInputProvider") }
    }
    /// Empty means AssemblyAI's default streaming model.
    @Published var assemblyAISpeechModel: String = storedString("assemblyAISpeechModel", defaultValue: "") {
        didSet { persist(assemblyAISpeechModel, forKey: "assemblyAISpeechModel") }
    }
    @Published var openAITranscriptionBaseURL: String = storedString("openAITranscriptionBaseURL", defaultValue: "https://api.openai.com/v1") {
        didSet { persist(openAITranscriptionBaseURL, forKey: "openAITranscriptionBaseURL") }
    }
    @Published var openAITranscriptionModel: String = storedString("openAITranscriptionModel", defaultValue: "gpt-transcribe") {
        didSet { persist(openAITranscriptionModel, forKey: "openAITranscriptionModel") }
    }
    /// ISO language code like "en" or "es". "auto" lets the recognizer decide.
    @Published var spokenLanguageCode: String = storedString("spokenLanguageCode", defaultValue: "auto") {
        didSet { persist(spokenLanguageCode, forKey: "spokenLanguageCode") }
    }

    // MARK: - Hotkeys

    @Published var pushToTalkChord: String = storedString("pushToTalkChord", defaultValue: ModifierChordOption.controlOption.rawValue) {
        didSet { persist(pushToTalkChord, forKey: "pushToTalkChord") }
    }
    @Published var dictationChord: String = storedString("dictationChord", defaultValue: ModifierChordOption.functionControl.rawValue) {
        didSet { persist(dictationChord, forKey: "dictationChord") }
    }
    @Published var textInputTrigger: String = storedString("textInputTrigger", defaultValue: DoubleTapTriggerOption.doubleTapControl.rawValue) {
        didSet { persist(textInputTrigger, forKey: "textInputTrigger") }
    }

    // MARK: - Dictation

    @Published var isDictationCleanupEnabled: Bool = storedBool("isDictationCleanupEnabled", defaultValue: true) {
        didSet { persist(isDictationCleanupEnabled, forKey: "isDictationCleanupEnabled") }
    }
    /// Words and names Clicky should always spell correctly (custom dictionary).
    @Published var customDictionaryWords: [String] = storedStringArray("customDictionaryWords") {
        didSet { persist(customDictionaryWords, forKey: "customDictionaryWords") }
    }

    // MARK: - Assistant Behavior

    @Published var isOnScreenDrawingEnabled: Bool = storedBool("isOnScreenDrawingEnabled", defaultValue: true) {
        didSet { persist(isOnScreenDrawingEnabled, forKey: "isOnScreenDrawingEnabled") }
    }
    @Published var isUserSketchEnabled: Bool = storedBool("isUserSketchEnabled", defaultValue: true) {
        didSet { persist(isUserSketchEnabled, forKey: "isUserSketchEnabled") }
    }
    @Published var areWalkthroughsEnabled: Bool = storedBool("areWalkthroughsEnabled", defaultValue: true) {
        didSet { persist(areWalkthroughsEnabled, forKey: "areWalkthroughsEnabled") }
    }
    @Published var walkthroughMaximumSteps: Int = storedInteger("walkthroughMaximumSteps", defaultValue: 15) {
        didSet { persist(walkthroughMaximumSteps, forKey: "walkthroughMaximumSteps") }
    }
    @Published var areNextStepSuggestionsEnabled: Bool = storedBool("areNextStepSuggestionsEnabled", defaultValue: true) {
        didSet { persist(areNextStepSuggestionsEnabled, forKey: "areNextStepSuggestionsEnabled") }
    }
    @Published var shouldSpeakTypedReplies: Bool = storedBool("shouldSpeakTypedReplies", defaultValue: true) {
        didSet { persist(shouldSpeakTypedReplies, forKey: "shouldSpeakTypedReplies") }
    }
    @Published var shouldShowCaptions: Bool = storedBool("shouldShowCaptions", defaultValue: true) {
        didSet { persist(shouldShowCaptions, forKey: "shouldShowCaptions") }
    }
    @Published var isMemoryEnabled: Bool = storedBool("isMemoryEnabled", defaultValue: true) {
        didSet { persist(isMemoryEnabled, forKey: "isMemoryEnabled") }
    }
    /// Lets Clicky type into the focused text field or replace selected text when asked.
    @Published var isTypingForUserEnabled: Bool = storedBool("isTypingForUserEnabled", defaultValue: true) {
        didSet { persist(isTypingForUserEnabled, forKey: "isTypingForUserEnabled") }
    }

    // MARK: - Agents, Drive and Routines

    @Published var areAgentsEnabled: Bool = storedBool("areAgentsEnabled", defaultValue: true) {
        didSet { persist(areAgentsEnabled, forKey: "areAgentsEnabled") }
    }
    @Published var maximumConcurrentAgents: Int = storedInteger("maximumConcurrentAgents", defaultValue: 3) {
        didSet { persist(maximumConcurrentAgents, forKey: "maximumConcurrentAgents") }
    }
    @Published var agentShellCommandPolicy: String = storedString("agentShellCommandPolicy", defaultValue: ToolApprovalPolicy.askEveryTime.rawValue) {
        didSet { persist(agentShellCommandPolicy, forKey: "agentShellCommandPolicy") }
    }
    @Published var computerControlPolicy: String = storedString("computerControlPolicy", defaultValue: ToolApprovalPolicy.askEveryTime.rawValue) {
        didSet { persist(computerControlPolicy, forKey: "computerControlPolicy") }
    }
    @Published var agentWorkspaceFolderPath: String = storedString(
        "agentWorkspaceFolderPath",
        defaultValue: (NSHomeDirectory() as NSString).appendingPathComponent("Documents/Clicky Agents")
    ) {
        didSet { persist(agentWorkspaceFolderPath, forKey: "agentWorkspaceFolderPath") }
    }
    @Published var shouldAnnounceAgentCompletion: Bool = storedBool("shouldAnnounceAgentCompletion", defaultValue: true) {
        didSet { persist(shouldAnnounceAgentCompletion, forKey: "shouldAnnounceAgentCompletion") }
    }
    @Published var areRoutinesEnabled: Bool = storedBool("areRoutinesEnabled", defaultValue: true) {
        didSet { persist(areRoutinesEnabled, forKey: "areRoutinesEnabled") }
    }

    // MARK: - Privacy

    /// Off by default: the upstream project sent usage events (including
    /// transcripts) to the original author's PostHog project.
    @Published var isAnonymousAnalyticsEnabled: Bool = storedBool("isAnonymousAnalyticsEnabled", defaultValue: false) {
        didSet { persist(isAnonymousAnalyticsEnabled, forKey: "isAnonymousAnalyticsEnabled") }
    }

    private init() {}

    // MARK: - Typed Accessors

    var speechOutputProviderKind: SpeechOutputProviderKind {
        SpeechOutputProviderKind(rawValue: speechOutputProvider) ?? .systemVoice
    }

    var speechInputProviderKind: SpeechInputProviderKind {
        SpeechInputProviderKind(rawValue: speechInputProvider) ?? .appleSpeech
    }

    var hotkeyConfiguration: ClickyHotkeyConfiguration {
        ClickyHotkeyConfiguration(
            pushToTalkChord: ModifierChordOption(rawValue: pushToTalkChord) ?? .controlOption,
            dictationChord: ModifierChordOption(rawValue: dictationChord) ?? .functionControl,
            textInputTrigger: DoubleTapTriggerOption(rawValue: textInputTrigger) ?? .doubleTapControl
        )
    }

    var agentShellCommandApprovalPolicy: ToolApprovalPolicy {
        ToolApprovalPolicy(rawValue: agentShellCommandPolicy) ?? .askEveryTime
    }

    var computerControlApprovalPolicy: ToolApprovalPolicy {
        ToolApprovalPolicy(rawValue: computerControlPolicy) ?? .askEveryTime
    }

    /// nil when the user picked "auto".
    var explicitSpokenLanguageCode: String? {
        let trimmedLanguageCode = spokenLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (trimmedLanguageCode.isEmpty || trimmedLanguageCode == "auto") ? nil : trimmedLanguageCode
    }

    var clickyWorkerAccessToken: String? {
        KeychainStore.readSecret(forAccount: KeychainAccounts.clickyWorkerAccessToken)
    }

    // MARK: - Endpoint Builders

    func apiKey(forPresetID presetID: String) -> String? {
        let preset = AIProviderCatalog.preset(withID: presetID)
        guard preset.acceptsAPIKey else { return nil }
        return KeychainStore.readSecret(forAccount: preset.keychainAccount)
    }

    /// The Clicky Worker preset has no fixed URL, so it borrows the Worker URL setting.
    private func effectiveBaseURLOverride(presetID: String, baseURLOverride: String) -> String {
        if presetID == AIProviderCatalog.clickyWorkerPresetID && baseURLOverride.trimmingCharacters(in: .whitespaces).isEmpty {
            return clickyWorkerBaseURL
        }
        return baseURLOverride
    }

    func makeVoiceEndpointConfiguration(useDeepModel: Bool = false) throws -> AIEndpointConfiguration {
        let trimmedDeepModel = voiceDeepModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = (useDeepModel && !trimmedDeepModel.isEmpty) ? trimmedDeepModel : voiceModel
        let effectiveReasoningEffort = useDeepModel ? nil : voiceReasoningEffort
        return try AIProviderCatalog.makeEndpointConfiguration(
            presetID: voiceProviderPresetID,
            baseURLOverride: effectiveBaseURLOverride(presetID: voiceProviderPresetID, baseURLOverride: voiceBaseURLOverride),
            model: effectiveModel,
            apiKey: apiKey(forPresetID: voiceProviderPresetID),
            reasoningEffort: effectiveReasoningEffort,
            clickyWorkerAccessToken: clickyWorkerAccessToken
        )
    }

    func makeAgentEndpointConfiguration() throws -> AIEndpointConfiguration {
        if agentUsesVoiceProvider {
            // Same provider and key, but the agent model and effort.
            return try AIProviderCatalog.makeEndpointConfiguration(
                presetID: voiceProviderPresetID,
                baseURLOverride: effectiveBaseURLOverride(presetID: voiceProviderPresetID, baseURLOverride: voiceBaseURLOverride),
                model: agentModel.trimmingCharacters(in: .whitespaces).isEmpty ? voiceModel : agentModel,
                apiKey: apiKey(forPresetID: voiceProviderPresetID),
                reasoningEffort: agentReasoningEffort,
                clickyWorkerAccessToken: clickyWorkerAccessToken
            )
        }

        return try AIProviderCatalog.makeEndpointConfiguration(
            presetID: agentProviderPresetID,
            baseURLOverride: effectiveBaseURLOverride(presetID: agentProviderPresetID, baseURLOverride: agentBaseURLOverride),
            model: agentModel,
            apiKey: apiKey(forPresetID: agentProviderPresetID),
            reasoningEffort: agentReasoningEffort,
            clickyWorkerAccessToken: clickyWorkerAccessToken
        )
    }

    /// An endpoint good enough to list models or test a key, even before a
    /// model has been picked (listing models doesn't need one).
    func makeEndpointConfigurationForModelListing(presetID: String, baseURLOverride: String) throws -> AIEndpointConfiguration {
        try AIProviderCatalog.makeEndpointConfiguration(
            presetID: presetID,
            baseURLOverride: effectiveBaseURLOverride(presetID: presetID, baseURLOverride: baseURLOverride),
            model: "model-listing",
            apiKey: apiKey(forPresetID: presetID),
            reasoningEffort: nil,
            clickyWorkerAccessToken: clickyWorkerAccessToken
        )
    }

    /// True once the voice model has everything it needs to make a request.
    var isVoiceModelConfigured: Bool {
        (try? makeVoiceEndpointConfiguration()) != nil
    }

    /// A short "Claude (Anthropic) · claude-sonnet-5-5" style label for the menu bar panel.
    var voiceModelSummary: String {
        let preset = AIProviderCatalog.preset(withID: voiceProviderPresetID)
        let shortProviderName = preset.displayName.components(separatedBy: " (").first ?? preset.displayName
        let trimmedVoiceModel = voiceModel.trimmingCharacters(in: .whitespaces)
        return trimmedVoiceModel.isEmpty ? shortProviderName : "\(shortProviderName) · \(trimmedVoiceModel)"
    }

    /// Applies a preset's starter models when the user switches providers,
    /// so they're never left with a Claude model name on an OpenAI endpoint.
    func applyVoiceProviderPreset(_ presetID: String) {
        let preset = AIProviderCatalog.preset(withID: presetID)
        voiceProviderPresetID = presetID
        voiceBaseURLOverride = ""
        voiceModel = preset.defaultVoiceModel
        voiceDeepModel = ""
        if agentUsesVoiceProvider {
            agentModel = preset.defaultAgentModel
        }
    }

    func applyAgentProviderPreset(_ presetID: String) {
        let preset = AIProviderCatalog.preset(withID: presetID)
        agentProviderPresetID = presetID
        agentBaseURLOverride = ""
        agentModel = preset.defaultAgentModel
    }
}
