//
//  ClickySettingsView.swift
//  leanring-buddy
//
//  The Settings tab of the Clicky window. This is where any AI gets
//  connected: pick a provider (Claude, OpenAI, Gemini, OpenRouter, a local
//  Ollama/LM Studio model, or any compatible URL), paste a key, choose a
//  model — plus voices, speech recognition, shortcuts and features.
//

import AppKit
import SwiftUI

struct ClickySettingsView: View {
    @ObservedObject var settings: ClickySettings
    @ObservedObject var companionManager: CompanionManager

    @State private var systemVoiceOptions: [SpeechOutputManager.SystemVoiceOption] = []

    private static let openAIVoiceNames = ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse"]
    private static let languageCodes = ["auto", "en", "es", "fr", "de", "it", "pt", "nl", "sv", "da", "no", "fi", "pl", "cs", "tr", "ru", "uk", "el", "ar", "he", "hi", "ur", "bn", "ta", "th", "vi", "id", "ms", "ja", "ko", "zh"]

    var body: some View {
        Form {
            voiceModelSection
            agentModelSection
            clickyWorkerSection
            speechOutputSection
            speechInputSection
            shortcutsSection
            dictationSection
            behaviorSection
            agentsSection
            privacySection
            aboutSection
        }
        .formStyle(.grouped)
        .onAppear {
            if systemVoiceOptions.isEmpty {
                systemVoiceOptions = SpeechOutputManager.availableSystemVoiceOptions()
            }
        }
    }

    // MARK: - AI Models

    private var voiceModelSection: some View {
        let voicePreset = AIProviderCatalog.preset(withID: settings.voiceProviderPresetID)
        return Section {
            Picker("Provider", selection: Binding(
                get: { settings.voiceProviderPresetID },
                set: { settings.applyVoiceProviderPreset($0) }
            )) {
                ForEach(AIProviderCatalog.allPresets) { preset in
                    Text(preset.displayName).tag(preset.id)
                }
            }

            if let setupNote = voicePreset.setupNote {
                Text(setupNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if voicePreset.acceptsAPIKey {
                LabeledContent("API key") {
                    SecretKeyField(placeholder: voicePreset.requiresAPIKey ? "Paste your key" : "Optional", keychainAccount: voicePreset.keychainAccount, helpURLString: voicePreset.apiKeyHelpURL)
                }
            }

            if voicePreset.id != AIProviderCatalog.clickyWorkerPresetID {
                TextField("Base URL", text: $settings.voiceBaseURLOverride, prompt: Text(voicePreset.defaultBaseURL.isEmpty ? "https://your-server/v1" : voicePreset.defaultBaseURL))
            }

            ModelSelectionRow(
                title: "Model",
                modelIdentifier: $settings.voiceModel,
                presetID: settings.voiceProviderPresetID,
                baseURLOverride: settings.voiceBaseURLOverride,
                settings: settings
            )

            ModelSelectionRow(
                title: "Deep model (optional)",
                modelIdentifier: $settings.voiceDeepModel,
                presetID: settings.voiceProviderPresetID,
                baseURLOverride: settings.voiceBaseURLOverride,
                settings: settings
            )

            if voicePreset.wireProtocol == .anthropicMessages {
                Picker("Reasoning effort", selection: $settings.voiceReasoningEffort) {
                    ForEach(ReasoningEffortOption.allCases) { effortOption in
                        Text(effortOption.displayName).tag(effortOption.rawValue)
                    }
                }
            }

            ConnectionTestRow(makeEndpointConfiguration: { try settings.makeVoiceEndpointConfiguration() })
        } header: {
            Text("AI model — voice & chat")
        } footer: {
            Text("This model sees your screen and talks back, so pick one that accepts images. The optional deep model is used when you ask for detail (\"explain in depth\"). Keys are stored in your Mac's Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var agentModelSection: some View {
        let effectiveAgentPresetID = settings.agentUsesVoiceProvider ? settings.voiceProviderPresetID : settings.agentProviderPresetID
        let effectiveAgentBaseURL = settings.agentUsesVoiceProvider ? settings.voiceBaseURLOverride : settings.agentBaseURLOverride
        let agentPreset = AIProviderCatalog.preset(withID: effectiveAgentPresetID)
        return Section {
            Toggle("Use the same provider and key as voice", isOn: $settings.agentUsesVoiceProvider)

            if !settings.agentUsesVoiceProvider {
                Picker("Provider", selection: Binding(
                    get: { settings.agentProviderPresetID },
                    set: { settings.applyAgentProviderPreset($0) }
                )) {
                    ForEach(AIProviderCatalog.allPresets) { preset in
                        Text(preset.displayName).tag(preset.id)
                    }
                }
                if agentPreset.acceptsAPIKey {
                    LabeledContent("API key") {
                        SecretKeyField(placeholder: "Paste your key", keychainAccount: agentPreset.keychainAccount, helpURLString: agentPreset.apiKeyHelpURL)
                    }
                }
                if agentPreset.id != AIProviderCatalog.clickyWorkerPresetID {
                    TextField("Base URL", text: $settings.agentBaseURLOverride, prompt: Text(agentPreset.defaultBaseURL.isEmpty ? "https://your-server/v1" : agentPreset.defaultBaseURL))
                }
            }

            ModelSelectionRow(
                title: "Agent model",
                modelIdentifier: $settings.agentModel,
                presetID: effectiveAgentPresetID,
                baseURLOverride: effectiveAgentBaseURL,
                settings: settings
            )

            if agentPreset.wireProtocol == .anthropicMessages {
                Picker("Reasoning effort", selection: $settings.agentReasoningEffort) {
                    ForEach(ReasoningEffortOption.allCases) { effortOption in
                        Text(effortOption.displayName).tag(effortOption.rawValue)
                    }
                }
            }

            ConnectionTestRow(makeEndpointConfiguration: { try settings.makeAgentEndpointConfiguration() })
        } header: {
            Text("AI model — agents & Drive")
        } footer: {
            Text("Agents do long, multi-step work with tools, so a stronger model works best. The model must support tool calling.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var clickyWorkerSection: some View {
        Section {
            TextField("Worker URL", text: $settings.clickyWorkerBaseURL, prompt: Text("https://your-worker.your-subdomain.workers.dev"))
            LabeledContent("Access token") {
                SecretKeyField(placeholder: "Optional (CLICKY_ACCESS_TOKEN)", keychainAccount: KeychainAccounts.clickyWorkerAccessToken, helpURLString: nil)
            }
        } header: {
            Text("Clicky Worker (optional)")
        } footer: {
            Text("Only needed if you deployed the Cloudflare Worker in the worker/ folder to keep keys off this Mac. Then choose \"Clicky Worker\" as the provider for chat, voice or speech recognition.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Voice

    private var speechOutputSection: some View {
        Section {
            Picker("Voice provider", selection: $settings.speechOutputProvider) {
                ForEach(SpeechOutputProviderKind.allCases) { providerKind in
                    Text(providerKind.displayName).tag(providerKind.rawValue)
                }
            }

            switch settings.speechOutputProviderKind {
            case .systemVoice:
                Picker("Voice", selection: $settings.systemVoiceIdentifier) {
                    Text("Automatic (best voice for your language)").tag("")
                    ForEach(systemVoiceOptions) { voiceOption in
                        Text(voiceOption.displayName).tag(voiceOption.identifier)
                    }
                }
                Text("For more natural voices, download Enhanced or Premium voices in System Settings → Accessibility → Spoken Content → System Voice → Manage Voices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

            case .elevenLabs:
                LabeledContent("ElevenLabs key") {
                    SecretKeyField(placeholder: "Paste your key", keychainAccount: KeychainAccounts.elevenLabsAPIKey, helpURLString: "https://elevenlabs.io/app/settings/api-keys")
                }
                TextField("Voice ID", text: $settings.elevenLabsVoiceID, prompt: Text("Default: Rachel (\(SpeechOutputManager.defaultElevenLabsVoiceID))"))
                TextField("Model", text: $settings.elevenLabsModelID, prompt: Text("eleven_flash_v2_5"))

            case .openAICompatible:
                TextField("Base URL", text: $settings.openAISpeechBaseURL, prompt: Text("https://api.openai.com/v1"))
                LabeledContent("API key") {
                    SecretKeyField(placeholder: "Leave empty to reuse your OpenAI chat key", keychainAccount: KeychainAccounts.openAISpeechAPIKey, helpURLString: nil)
                }
                TextField("Model", text: $settings.openAISpeechModel, prompt: Text("gpt-4o-mini-tts"))
                Picker("Voice", selection: $settings.openAISpeechVoice) {
                    ForEach(Self.openAIVoiceNames, id: \.self) { voiceName in
                        Text(voiceName).tag(voiceName)
                    }
                    if !Self.openAIVoiceNames.contains(settings.openAISpeechVoice) {
                        Text(settings.openAISpeechVoice).tag(settings.openAISpeechVoice)
                    }
                }

            case .clickyWorker:
                Text("Uses your Worker's /tts route (ElevenLabs, with the voice set in wrangler.toml).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

            case .off:
                Text("Clicky won't speak; replies appear as captions next to the cursor.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            LabeledContent("Speed") {
                HStack {
                    Slider(value: $settings.speechPlaybackRate, in: 0.5...1.5, step: 0.05)
                    Text(String(format: "%.2fx", settings.speechPlaybackRate))
                        .monospacedDigit()
                        .frame(width: 50, alignment: .trailing)
                }
            }

            Button("Test voice") {
                companionManager.speechOutputManager.speakImmediately("hey! this is how i sound. hold \(settings.hotkeyConfiguration.pushToTalkChord.displayText.replacingOccurrences(of: "+", with: "and")) any time to talk to me.")
            }
        } header: {
            Text("Voice")
        }
    }

    private var speechInputSection: some View {
        Section {
            Picker("Speech recognition", selection: $settings.speechInputProvider) {
                ForEach(SpeechInputProviderKind.allCases) { providerKind in
                    Text(providerKind.displayName).tag(providerKind.rawValue)
                }
            }

            switch settings.speechInputProviderKind {
            case .appleSpeech:
                Text("Runs on your Mac. Allow Speech Recognition when macOS asks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .assemblyAI:
                LabeledContent("AssemblyAI key") {
                    SecretKeyField(placeholder: "Paste your key", keychainAccount: KeychainAccounts.assemblyAIAPIKey, helpURLString: "https://www.assemblyai.com/dashboard")
                }
                TextField("Model (optional)", text: $settings.assemblyAISpeechModel, prompt: Text("AssemblyAI's default streaming model"))
            case .openAICompatible:
                TextField("Base URL", text: $settings.openAITranscriptionBaseURL, prompt: Text("https://api.openai.com/v1"))
                LabeledContent("API key") {
                    SecretKeyField(placeholder: "Leave empty to reuse your OpenAI chat key", keychainAccount: KeychainAccounts.openAITranscriptionAPIKey, helpURLString: nil)
                }
                TextField("Model", text: $settings.openAITranscriptionModel, prompt: Text("gpt-transcribe"))
                Text("Also works with Groq (base URL https://api.groq.com/openai/v1, model whisper-large-v3) or a local Whisper server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .clickyWorker:
                Text("Uses your Worker's /transcribe-token route (AssemblyAI).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Language", selection: $settings.spokenLanguageCode) {
                ForEach(Self.languageCodes, id: \.self) { languageCode in
                    Text(Self.displayName(forLanguageCode: languageCode)).tag(languageCode)
                }
            }
        } header: {
            Text("Speech recognition")
        } footer: {
            Text("If a cloud provider is missing its key, Clicky falls back to Apple Speech so talking always works.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static func displayName(forLanguageCode languageCode: String) -> String {
        if languageCode == "auto" {
            return "Automatic"
        }
        return Locale.current.localizedString(forLanguageCode: languageCode)?.capitalized ?? languageCode
    }

    // MARK: - Shortcuts and Dictation

    private var shortcutsSection: some View {
        Section {
            Picker("Talk to Clicky (hold)", selection: $settings.pushToTalkChord) {
                ForEach(ModifierChordOption.allCases.filter { $0 != .off }) { chordOption in
                    Text(chordOption.displayText).tag(chordOption.rawValue)
                }
            }
            Picker("Dictate into any app (hold)", selection: $settings.dictationChord) {
                ForEach(ModifierChordOption.allCases) { chordOption in
                    Text(chordOption.displayText).tag(chordOption.rawValue)
                }
            }
            Picker("Type a question", selection: $settings.textInputTrigger) {
                ForEach(DoubleTapTriggerOption.allCases) { triggerOption in
                    Text(triggerOption.displayText).tag(triggerOption.rawValue)
                }
            }
        } header: {
            Text("Shortcuts")
        } footer: {
            Text("Esc stops Clicky talking, ends a walkthrough, and takes control back from Drive. While holding the talk shortcut you can draw on screen with the mouse to point at things.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var dictationSection: some View {
        Section {
            Toggle("Clean up dictation with AI (punctuation, filler words)", isOn: $settings.isDictationCleanupEnabled)
            TextField("Custom dictionary", text: customDictionaryBinding, prompt: Text("Names and words to always spell right, comma separated"))
        } header: {
            Text("Dictation")
        }
    }

    private var customDictionaryBinding: Binding<String> {
        Binding(
            get: { settings.customDictionaryWords.joined(separator: ", ") },
            set: { editedDictionaryText in
                settings.customDictionaryWords = editedDictionaryText
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    // MARK: - Features

    private var behaviorSection: some View {
        Section {
            Toggle("Show Clicky next to the cursor all the time", isOn: Binding(
                get: { companionManager.isClickyCursorEnabled },
                set: { companionManager.setClickyCursorEnabled($0) }
            ))
            Toggle("Draw on screen (circles, arrows, highlights)", isOn: $settings.isOnScreenDrawingEnabled)
            Toggle("Let me sketch on screen while holding the talk shortcut", isOn: $settings.isUserSketchEnabled)
            Toggle("Step-by-step walkthroughs", isOn: $settings.areWalkthroughsEnabled)
            Stepper("Walkthroughs go up to \(settings.walkthroughMaximumSteps) steps", value: $settings.walkthroughMaximumSteps, in: 3...30)
            Toggle("Suggest next steps after answers", isOn: $settings.areNextStepSuggestionsEnabled)
            Toggle("Captions under the cursor", isOn: $settings.shouldShowCaptions)
            Toggle("Speak replies to typed questions", isOn: $settings.shouldSpeakTypedReplies)
            Toggle("Let Clicky type and rewrite text for me", isOn: $settings.isTypingForUserEnabled)
            Toggle("Remember my preferences (memory)", isOn: $settings.isMemoryEnabled)
        } header: {
            Text("Assistant")
        }
    }

    private var agentsSection: some View {
        Section {
            Toggle("Background agents", isOn: $settings.areAgentsEnabled)
            Stepper("Run up to \(settings.maximumConcurrentAgents) agents at once", value: $settings.maximumConcurrentAgents, in: 1...8)
            Picker("Agents running shell commands", selection: $settings.agentShellCommandPolicy) {
                ForEach(ToolApprovalPolicy.allCases) { approvalPolicy in
                    Text(approvalPolicy.displayName).tag(approvalPolicy.rawValue)
                }
            }
            Picker("Using my mouse and keyboard", selection: $settings.computerControlPolicy) {
                ForEach(ToolApprovalPolicy.allCases) { approvalPolicy in
                    Text(approvalPolicy.displayName).tag(approvalPolicy.rawValue)
                }
            }
            LabeledContent("Agent workspace") {
                HStack {
                    Text(settings.agentWorkspaceFolderPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Button("Choose…") {
                        chooseAgentWorkspaceFolder()
                    }
                }
            }
            Toggle("Say when an agent finishes", isOn: $settings.shouldAnnounceAgentCompletion)
            Toggle("Run routines on schedule", isOn: $settings.areRoutinesEnabled)
            LabeledContent("Brave Search key") {
                SecretKeyField(placeholder: "Optional — better web search for agents", keychainAccount: KeychainAccounts.braveSearchAPIKey, helpURLString: "https://brave.com/search/api/")
            }
        } header: {
            Text("Agents, Drive & routines")
        } footer: {
            Text("Without a Brave key, agents search with DuckDuckGo. Drive and clicks move your real mouse; move it or press Esc to take over.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func chooseAgentWorkspaceFolder() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.prompt = "Use folder"
        if openPanel.runModal() == .OK, let chosenFolderURL = openPanel.url {
            settings.agentWorkspaceFolderPath = chosenFolderURL.path
        }
    }

    private var privacySection: some View {
        Section {
            Toggle("Share anonymous usage analytics (after restart)", isOn: $settings.isAnonymousAnalyticsEnabled)
            Text("Clicky only looks at your screen when you press a hotkey or an agent you started needs to. Screenshots go straight to the AI provider you chose and are never saved. API keys live in your Keychain; memory, agent files and routines stay on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Privacy")
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
            Text("Clicky is open source under the MIT license, originally created by Farza. This build connects to whichever AI you choose.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let projectURL = URL(string: "https://github.com/farzaa/clicky") {
                Link("Original project on GitHub", destination: projectURL)
            }
        } header: {
            Text("About")
        }
    }
}

// MARK: - Reusable Rows

/// A secure field that saves straight to the Keychain and never shows the stored value.
struct SecretKeyField: View {
    let placeholder: String
    let keychainAccount: String
    let helpURLString: String?

    @State private var enteredSecret: String = ""
    @State private var hasSavedSecret = false

    var body: some View {
        HStack(spacing: 6) {
            SecureField(hasSavedSecret ? "Saved ✓ (type to replace)" : placeholder, text: $enteredSecret)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveEnteredSecret)
            Button("Save", action: saveEnteredSecret)
                .disabled(enteredSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if hasSavedSecret {
                Button("Remove") {
                    KeychainStore.deleteSecret(forAccount: keychainAccount)
                    hasSavedSecret = false
                }
            }
            if let helpURLString, let helpURL = URL(string: helpURLString) {
                Link("Get a key", destination: helpURL)
                    .font(.caption)
            }
        }
        .onAppear {
            hasSavedSecret = KeychainStore.hasSecret(forAccount: keychainAccount)
        }
        .onChange(of: keychainAccount) { newKeychainAccount in
            enteredSecret = ""
            hasSavedSecret = KeychainStore.hasSecret(forAccount: newKeychainAccount)
        }
    }

    private func saveEnteredSecret() {
        let trimmedSecret = enteredSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else { return }
        KeychainStore.saveSecret(trimmedSecret, forAccount: keychainAccount)
        enteredSecret = ""
        hasSavedSecret = true
    }
}

/// A model name field with suggestions and a live list from the provider.
struct ModelSelectionRow: View {
    let title: String
    @Binding var modelIdentifier: String
    let presetID: String
    let baseURLOverride: String
    @ObservedObject var settings: ClickySettings

    @State private var fetchedModelIdentifiers: [String] = []
    @State private var fetchStatusText: String?
    @State private var isFetchingModels = false

    var body: some View {
        let preset = AIProviderCatalog.preset(withID: presetID)
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                HStack(spacing: 6) {
                    TextField("model name", text: $modelIdentifier)
                        .textFieldStyle(.roundedBorder)
                    Menu("Pick") {
                        if !preset.suggestedModels.isEmpty {
                            Section("Suggested") {
                                ForEach(preset.suggestedModels, id: \.self) { suggestedModel in
                                    Button(suggestedModel) {
                                        modelIdentifier = suggestedModel
                                    }
                                }
                            }
                        }
                        if !fetchedModelIdentifiers.isEmpty {
                            Section("From your provider") {
                                ForEach(Array(fetchedModelIdentifiers.prefix(400)), id: \.self) { fetchedModel in
                                    Button(fetchedModel) {
                                        modelIdentifier = fetchedModel
                                    }
                                }
                            }
                        }
                        if preset.suggestedModels.isEmpty && fetchedModelIdentifiers.isEmpty {
                            Text("Press Fetch models first")
                        }
                    }
                    .frame(width: 70)
                    if preset.modelsPath != nil {
                        Button(isFetchingModels ? "Fetching…" : "Fetch models") {
                            fetchModels()
                        }
                        .disabled(isFetchingModels)
                    }
                }
            }
            if let fetchStatusText {
                Text(fetchStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: presetID) { _ in
            fetchedModelIdentifiers = []
            fetchStatusText = nil
        }
    }

    private func fetchModels() {
        isFetchingModels = true
        fetchStatusText = nil
        Task {
            do {
                let listingEndpointConfiguration = try settings.makeEndpointConfigurationForModelListing(
                    presetID: presetID,
                    baseURLOverride: baseURLOverride
                )
                let modelIdentifiers = try await AIChatClient(endpointConfiguration: listingEndpointConfiguration).fetchAvailableModelIdentifiers()
                fetchedModelIdentifiers = modelIdentifiers
                fetchStatusText = modelIdentifiers.isEmpty ? "The provider returned no models." : "Found \(modelIdentifiers.count) models — open Pick to choose one."
            } catch {
                fetchStatusText = "Couldn't list models: \(error.localizedDescription)"
            }
            isFetchingModels = false
        }
    }
}

/// Sends a tiny request to prove the provider, key and model work.
struct ConnectionTestRow: View {
    let makeEndpointConfiguration: () throws -> AIEndpointConfiguration

    @State private var testStatusText: String?
    @State private var didTestSucceed = false
    @State private var isTesting = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Button(isTesting ? "Testing…" : "Test connection") {
                runConnectionTest()
            }
            .disabled(isTesting)
            if let testStatusText {
                Text(testStatusText)
                    .font(.caption)
                    .foregroundStyle(didTestSucceed ? Color.green : Color.red)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
    }

    private func runConnectionTest() {
        isTesting = true
        testStatusText = nil
        Task {
            do {
                let endpointConfiguration = try makeEndpointConfiguration()
                let replyText = try await AIChatClient(endpointConfiguration: endpointConfiguration).sendConnectionTestMessage()
                didTestSucceed = true
                testStatusText = "✓ \(endpointConfiguration.model) replied: \(replyText.prefix(60))"
            } catch {
                didTestSucceed = false
                testStatusText = "✗ \(error.localizedDescription)"
            }
            isTesting = false
        }
    }
}
