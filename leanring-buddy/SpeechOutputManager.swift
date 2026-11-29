//
//  SpeechOutputManager.swift
//  leanring-buddy
//
//  Speaks Clicky's replies with whichever voice the user picked: the Mac's
//  built-in voices (free, offline), ElevenLabs (directly or through the
//  Clicky Worker), or any OpenAI-compatible /audio/speech endpoint.
//
//  Replies are spoken sentence by sentence while the model is still
//  writing: each sentence starts synthesizing the moment it arrives, and
//  playback goes in order. That makes the first words come out about as
//  fast as the first sentence is generated instead of after the whole reply.
//

import AVFoundation
import Combine
import Foundation

@MainActor
final class SpeechOutputManager: ObservableObject {
    @Published private(set) var isSpeaking = false
    /// The sentence being spoken right now, shown as a caption next to the buddy.
    @Published private(set) var currentCaptionText: String = ""

    private final class PendingSpeechSegment {
        let text: String
        /// Network audio starts downloading immediately; nil for the Mac voice.
        var synthesisTask: Task<Data?, Never>?

        init(text: String) {
            self.text = text
        }
    }

    private static let sharedURLSession: URLSession = {
        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 30
        sessionConfiguration.timeoutIntervalForResource = 90
        return URLSession(configuration: sessionConfiguration)
    }()

    /// ElevenLabs' long-standing premade "Rachel" voice, used when no voice ID is set.
    static let defaultElevenLabsVoiceID = "21m00Tcm4TlvDq8ikWAM"

    private var pendingSpeechSegments: [PendingSpeechSegment] = []
    private var hasReceivedAllChunksForCurrentUtterance = true
    private var playbackLoopTask: Task<Void, Never>?
    private var currentUtteranceIdentifier = UUID()
    private var audioPlayer: AVAudioPlayer?
    private let systemSpeechSynthesizer = AVSpeechSynthesizer()
    private var onFirstAudioStartedForCurrentUtterance: (() -> Void)?
    private var hasStartedAudioForCurrentUtterance = false

    /// Kept for code that used to ask ElevenLabsTTSClient whether audio was playing.
    var isPlaying: Bool { isSpeaking }

    // MARK: - Public API

    /// Starts a new spoken reply, interrupting anything already playing.
    /// `onFirstAudioStarted` fires once, when the first sound actually plays.
    func beginUtterance(onFirstAudioStarted: (() -> Void)? = nil) {
        stopSpeaking()
        currentUtteranceIdentifier = UUID()
        hasReceivedAllChunksForCurrentUtterance = false
        hasStartedAudioForCurrentUtterance = false
        onFirstAudioStartedForCurrentUtterance = onFirstAudioStarted
    }

    /// Adds the next sentence (or few sentences) to the current reply.
    func enqueueSpeech(_ speechText: String) {
        let trimmedSpeechText = speechText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSpeechText.isEmpty else { return }

        let pendingSegment = PendingSpeechSegment(text: trimmedSpeechText)
        if usesNetworkSynthesis {
            pendingSegment.synthesisTask = Task { [weak self] in
                guard let self else { return nil }
                return await self.synthesizeNetworkAudio(for: trimmedSpeechText)
            }
        }
        pendingSpeechSegments.append(pendingSegment)
        startPlaybackLoopIfNeeded()
    }

    /// Signals that no more sentences will be added to the current reply.
    func finishUtterance() {
        hasReceivedAllChunksForCurrentUtterance = true
        if playbackLoopTask == nil && pendingSpeechSegments.isEmpty {
            isSpeaking = false
            currentCaptionText = ""
        }
    }

    /// Convenience for one-shot announcements ("your agent finished…").
    func speakImmediately(_ speechText: String, onFirstAudioStarted: (() -> Void)? = nil) {
        beginUtterance(onFirstAudioStarted: onFirstAudioStarted)
        let speechChunker = StreamingSpeechChunker()
        for speechChunk in speechChunker.finish(withFinalRawText: speechText) {
            enqueueSpeech(speechChunk)
        }
        finishUtterance()
    }

    /// Stops immediately and drops anything queued.
    func stopSpeaking() {
        currentUtteranceIdentifier = UUID()
        playbackLoopTask?.cancel()
        playbackLoopTask = nil
        for pendingSegment in pendingSpeechSegments {
            pendingSegment.synthesisTask?.cancel()
        }
        pendingSpeechSegments.removeAll()
        audioPlayer?.stop()
        audioPlayer = nil
        if systemSpeechSynthesizer.isSpeaking {
            systemSpeechSynthesizer.stopSpeaking(at: .immediate)
        }
        hasReceivedAllChunksForCurrentUtterance = true
        isSpeaking = false
        currentCaptionText = ""
    }

    /// Kept so callers that used ElevenLabsTTSClient.stopPlayback() still read naturally.
    func stopPlayback() {
        stopSpeaking()
    }

    func waitUntilFinishedSpeaking() async {
        while isSpeaking && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - Playback Loop

    private var usesNetworkSynthesis: Bool {
        switch ClickySettings.shared.speechOutputProviderKind {
        case .elevenLabs, .openAICompatible, .clickyWorker:
            return true
        case .systemVoice, .off:
            return false
        }
    }

    private var clampedPlaybackRate: Double {
        min(max(ClickySettings.shared.speechPlaybackRate, 0.5), 1.5)
    }

    private func startPlaybackLoopIfNeeded() {
        guard playbackLoopTask == nil else { return }
        let utteranceIdentifier = currentUtteranceIdentifier
        isSpeaking = true
        playbackLoopTask = Task { [weak self] in
            await self?.runPlaybackLoop(utteranceIdentifier: utteranceIdentifier)
        }
    }

    private func runPlaybackLoop(utteranceIdentifier: UUID) async {
        while !Task.isCancelled && utteranceIdentifier == currentUtteranceIdentifier {
            if pendingSpeechSegments.isEmpty {
                if hasReceivedAllChunksForCurrentUtterance { break }
                // The model is still writing the next sentence.
                try? await Task.sleep(nanoseconds: 40_000_000)
                continue
            }

            let nextSegment = pendingSpeechSegments.removeFirst()
            await speakSegment(nextSegment, utteranceIdentifier: utteranceIdentifier)
        }

        // Only clean up if a newer utterance hasn't already taken over.
        if utteranceIdentifier == currentUtteranceIdentifier {
            playbackLoopTask = nil
            isSpeaking = false
            currentCaptionText = ""
        }
    }

    private func speakSegment(_ segment: PendingSpeechSegment, utteranceIdentifier: UUID) async {
        currentCaptionText = segment.text

        if ClickySettings.shared.speechOutputProviderKind == .off {
            // Text-only mode: hold the caption long enough to read it.
            notifyFirstAudioStartedIfNeeded()
            let readingTimeSeconds = min(max(Double(segment.text.count) * 0.05, 1.5), 12)
            try? await Task.sleep(nanoseconds: UInt64(readingTimeSeconds * 1_000_000_000))
            return
        }

        if let synthesisTask = segment.synthesisTask {
            let synthesizedAudioData = await synthesisTask.value
            guard !Task.isCancelled, utteranceIdentifier == currentUtteranceIdentifier else { return }
            if let synthesizedAudioData, await playAudioData(synthesizedAudioData) {
                return
            }
            // The network voice failed — use the Mac voice so the answer is still heard.
            print("⚠️ Speech: network voice failed, falling back to the Mac voice for this sentence")
        }

        guard !Task.isCancelled, utteranceIdentifier == currentUtteranceIdentifier else { return }
        await speakWithSystemVoice(segment.text)
    }

    private func notifyFirstAudioStartedIfNeeded() {
        guard !hasStartedAudioForCurrentUtterance else { return }
        hasStartedAudioForCurrentUtterance = true
        let firstAudioCallback = onFirstAudioStartedForCurrentUtterance
        onFirstAudioStartedForCurrentUtterance = nil
        firstAudioCallback?()
    }

    private func playAudioData(_ audioData: Data) async -> Bool {
        do {
            let player = try AVAudioPlayer(data: audioData)
            player.enableRate = true
            player.rate = Float(clampedPlaybackRate)
            player.prepareToPlay()
            audioPlayer = player
            guard player.play() else { return false }
            notifyFirstAudioStartedIfNeeded()

            while player.isPlaying && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if Task.isCancelled {
                player.stop()
            }
            return true
        } catch {
            print("⚠️ Speech: couldn't play synthesized audio: \(error)")
            return false
        }
    }

    private func speakWithSystemVoice(_ speechText: String) async {
        let utterance = AVSpeechUtterance(string: speechText)
        utterance.voice = Self.resolveSystemVoice()
        let scaledRate = AVSpeechUtteranceDefaultSpeechRate * Float(clampedPlaybackRate)
        utterance.rate = min(max(scaledRate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        systemSpeechSynthesizer.speak(utterance)

        // The synthesizer takes a moment to report that it started.
        var startupWaitIterations = 0
        while !systemSpeechSynthesizer.isSpeaking && startupWaitIterations < 25 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 40_000_000)
            startupWaitIterations += 1
        }
        notifyFirstAudioStartedIfNeeded()

        while systemSpeechSynthesizer.isSpeaking && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if Task.isCancelled && systemSpeechSynthesizer.isSpeaking {
            systemSpeechSynthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Network Synthesis

    private func synthesizeNetworkAudio(for speechText: String) async -> Data? {
        let settings = ClickySettings.shared
        do {
            switch settings.speechOutputProviderKind {
            case .elevenLabs:
                guard let elevenLabsAPIKey = KeychainStore.readSecret(forAccount: KeychainAccounts.elevenLabsAPIKey) else {
                    print("⚠️ Speech: ElevenLabs selected but no API key saved")
                    return nil
                }
                let trimmedVoiceID = settings.elevenLabsVoiceID.trimmingCharacters(in: .whitespaces)
                let voiceID = trimmedVoiceID.isEmpty ? Self.defaultElevenLabsVoiceID : trimmedVoiceID
                guard let speechURL = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceID)") else { return nil }
                return try await requestElevenLabsAudio(
                    speechURL: speechURL,
                    speechText: speechText,
                    modelID: settings.elevenLabsModelID,
                    headers: ["xi-api-key": elevenLabsAPIKey]
                )

            case .clickyWorker:
                guard let speechURL = AIProviderCatalog.joinURL(baseURLString: settings.clickyWorkerBaseURL, path: "/tts") else {
                    print("⚠️ Speech: Clicky Worker selected but no Worker URL set")
                    return nil
                }
                var workerHeaders: [String: String] = [:]
                if let accessToken = settings.clickyWorkerAccessToken, !accessToken.isEmpty {
                    workerHeaders["X-Clicky-Token"] = accessToken
                }
                return try await requestElevenLabsAudio(
                    speechURL: speechURL,
                    speechText: speechText,
                    modelID: settings.elevenLabsModelID,
                    headers: workerHeaders
                )

            case .openAICompatible:
                guard let speechURL = AIProviderCatalog.joinURL(baseURLString: settings.openAISpeechBaseURL, path: "/audio/speech") else {
                    return nil
                }
                let savedSpeechKey = KeychainStore.readSecret(forAccount: KeychainAccounts.openAISpeechAPIKey)
                let effectiveSpeechKey = savedSpeechKey
                    ?? (settings.voiceProviderPresetID == "openai" ? settings.apiKey(forPresetID: "openai") : nil)
                return try await requestOpenAICompatibleAudio(
                    speechURL: speechURL,
                    speechText: speechText,
                    model: settings.openAISpeechModel,
                    voice: settings.openAISpeechVoice,
                    apiKey: effectiveSpeechKey
                )

            case .systemVoice, .off:
                return nil
            }
        } catch is CancellationError {
            return nil
        } catch {
            print("⚠️ Speech synthesis error: \(error.localizedDescription)")
            return nil
        }
    }

    private func requestElevenLabsAudio(
        speechURL: URL,
        speechText: String,
        modelID: String,
        headers: [String: String]
    ) async throws -> Data {
        var urlRequest = URLRequest(url: speechURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        for (headerName, headerValue) in headers {
            urlRequest.setValue(headerValue, forHTTPHeaderField: headerName)
        }

        let trimmedModelID = modelID.trimmingCharacters(in: .whitespaces)
        let requestBody: [String: Any] = [
            "text": speechText,
            "model_id": trimmedModelID.isEmpty ? "eleven_flash_v2_5" : trimmedModelID,
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75
            ]
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        return try await performAudioRequest(urlRequest, providerName: "ElevenLabs")
    }

    private func requestOpenAICompatibleAudio(
        speechURL: URL,
        speechText: String,
        model: String,
        voice: String,
        apiKey: String?
    ) async throws -> Data {
        var urlRequest = URLRequest(url: speechURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let trimmedModel = model.trimmingCharacters(in: .whitespaces)
        let trimmedVoice = voice.trimmingCharacters(in: .whitespaces)
        var requestBody: [String: Any] = [
            "model": trimmedModel.isEmpty ? "gpt-4o-mini-tts" : trimmedModel,
            "voice": trimmedVoice.isEmpty ? "marin" : trimmedVoice,
            "input": speechText,
            "response_format": "mp3"
        ]
        // Steerable OpenAI voices accept a style instruction; other servers may not.
        if trimmedModel.hasPrefix("gpt-") {
            requestBody["instructions"] = "Speak like a warm, friendly, upbeat tutor sitting next to the listener. Natural pace, conversational."
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        return try await performAudioRequest(urlRequest, providerName: "Speech API")
    }

    private func performAudioRequest(_ urlRequest: URLRequest, providerName: String) async throws -> Data {
        let (responseData, urlResponse) = try await Self.sharedURLSession.data(for: urlRequest)
        let httpStatusCode = (urlResponse as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(httpStatusCode) else {
            let responseText = String(data: responseData, encoding: .utf8) ?? ""
            throw AIChatClientError(
                httpStatusCode: httpStatusCode,
                providerMessage: AIChatClient.extractProviderErrorMessage(fromResponseBody: responseText),
                providerDisplayName: providerName
            )
        }
        return responseData
    }

    // MARK: - System Voices

    struct SystemVoiceOption: Identifiable, Hashable {
        let identifier: String
        let displayName: String
        var id: String { identifier }
    }

    /// The Mac's installed voices, best quality first, without the novelty voices.
    static func availableSystemVoiceOptions() -> [SystemVoiceOption] {
        let installedVoices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            !voice.identifier.contains("speech.synthesis.voice")
        }
        let sortedVoices = installedVoices.sorted { firstVoice, secondVoice in
            if firstVoice.language != secondVoice.language {
                return firstVoice.language < secondVoice.language
            }
            if firstVoice.quality.rawValue != secondVoice.quality.rawValue {
                return firstVoice.quality.rawValue > secondVoice.quality.rawValue
            }
            return firstVoice.name < secondVoice.name
        }
        return sortedVoices.map { voice in
            let qualityLabel: String
            switch voice.quality.rawValue {
            case 3: qualityLabel = " · premium"
            case 2: qualityLabel = " · enhanced"
            default: qualityLabel = ""
            }
            return SystemVoiceOption(
                identifier: voice.identifier,
                displayName: "\(voice.name) (\(voice.language))\(qualityLabel)"
            )
        }
    }

    static func resolveSystemVoice() -> AVSpeechSynthesisVoice? {
        let settings = ClickySettings.shared
        if !settings.systemVoiceIdentifier.isEmpty,
           let chosenVoice = AVSpeechSynthesisVoice(identifier: settings.systemVoiceIdentifier) {
            return chosenVoice
        }

        let languagePrefix = (settings.explicitSpokenLanguageCode
            ?? Locale.current.language.languageCode?.identifier
            ?? "en").lowercased()
        let currentRegionCode = Locale.current.region?.identifier.uppercased()

        let matchingVoices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            voice.language.lowercased().hasPrefix(languagePrefix)
                && !voice.identifier.contains("speech.synthesis.voice")
        }

        let bestVoice = matchingVoices.max { firstVoice, secondVoice in
            if firstVoice.quality.rawValue != secondVoice.quality.rawValue {
                return firstVoice.quality.rawValue < secondVoice.quality.rawValue
            }
            // Prefer the user's own region (en-GB in the UK, en-US in the US).
            let firstMatchesRegion = currentRegionCode.map { firstVoice.language.uppercased().hasSuffix($0) } ?? false
            let secondMatchesRegion = currentRegionCode.map { secondVoice.language.uppercased().hasSuffix($0) } ?? false
            return !firstMatchesRegion && secondMatchesRegion
        }

        return bestVoice ?? AVSpeechSynthesisVoice(language: languagePrefix)
    }
}
