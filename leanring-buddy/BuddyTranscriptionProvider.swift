//
//  BuddyTranscriptionProvider.swift
//  leanring-buddy
//
//  Shared protocol surface for voice transcription backends.
//

import AVFoundation
import Foundation

protocol BuddyStreamingTranscriptionSession: AnyObject {
    var finalTranscriptFallbackDelaySeconds: TimeInterval { get }
    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer)
    func requestFinalTranscript()
    func cancel()
}

protocol BuddyTranscriptionProvider {
    var displayName: String { get }
    var requiresSpeechRecognitionPermission: Bool { get }
    var isConfigured: Bool { get }
    var unavailableExplanation: String? { get }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession
}

/// Builds the speech-to-text provider the user picked in Settings → Voice Input.
/// Falls back to on-device Apple Speech whenever the chosen cloud provider
/// is missing a key, so push-to-talk always works.
enum BuddyTranscriptionProviderFactory {
    static func makeDefaultProvider() -> any BuddyTranscriptionProvider {
        let provider = resolveProviderFromSettings()
        print("🎙️ Transcription: using \(provider.displayName)")
        return provider
    }

    /// A string that changes whenever any setting that affects the provider
    /// changes, so the dictation manager knows when to rebuild it.
    static func currentConfigurationFingerprint() -> String {
        let settings = ClickySettings.shared
        return [
            settings.speechInputProvider,
            settings.assemblyAISpeechModel,
            settings.openAITranscriptionBaseURL,
            settings.openAITranscriptionModel,
            settings.spokenLanguageCode,
            settings.clickyWorkerBaseURL,
            KeychainStore.hasSecret(forAccount: KeychainAccounts.assemblyAIAPIKey) ? "aai-key" : "no-aai-key",
            KeychainStore.hasSecret(forAccount: KeychainAccounts.openAITranscriptionAPIKey) ? "oai-key" : "no-oai-key"
        ].joined(separator: "|")
    }

    private static func resolveProviderFromSettings() -> any BuddyTranscriptionProvider {
        let settings = ClickySettings.shared
        let languageCode = settings.explicitSpokenLanguageCode

        switch settings.speechInputProviderKind {
        case .appleSpeech:
            return AppleSpeechTranscriptionProvider(languageCode: languageCode)

        case .assemblyAI:
            guard let assemblyAIAPIKey = KeychainStore.readSecret(forAccount: KeychainAccounts.assemblyAIAPIKey),
                  !assemblyAIAPIKey.isEmpty else {
                print("⚠️ Transcription: AssemblyAI selected but no key saved, using Apple Speech")
                return AppleSpeechTranscriptionProvider(languageCode: languageCode)
            }
            return AssemblyAIStreamingTranscriptionProvider(
                temporaryTokenSource: .directAPIKey(assemblyAIAPIKey),
                speechModelIdentifier: settings.assemblyAISpeechModel,
                languageCode: languageCode
            )

        case .clickyWorker:
            guard let tokenEndpointURL = AIProviderCatalog.joinURL(
                baseURLString: settings.clickyWorkerBaseURL,
                path: "/transcribe-token"
            ) else {
                print("⚠️ Transcription: Clicky Worker selected but no Worker URL set, using Apple Speech")
                return AppleSpeechTranscriptionProvider(languageCode: languageCode)
            }
            return AssemblyAIStreamingTranscriptionProvider(
                temporaryTokenSource: .clickyWorker(
                    tokenEndpointURL: tokenEndpointURL,
                    accessToken: settings.clickyWorkerAccessToken
                ),
                speechModelIdentifier: settings.assemblyAISpeechModel,
                languageCode: languageCode
            )

        case .openAICompatible:
            let savedTranscriptionKey = KeychainStore.readSecret(forAccount: KeychainAccounts.openAITranscriptionAPIKey)
            // Reuse the chat key when the user's chat provider is OpenAI and no separate key was saved.
            let effectiveTranscriptionKey = savedTranscriptionKey
                ?? (settings.voiceProviderPresetID == "openai" ? settings.apiKey(forPresetID: "openai") : nil)
            let provider = OpenAIAudioTranscriptionProvider(
                apiKey: effectiveTranscriptionKey,
                baseURL: settings.openAITranscriptionBaseURL,
                modelName: settings.openAITranscriptionModel,
                languageCode: languageCode
            )
            guard provider.isConfigured else {
                return AppleSpeechTranscriptionProvider(languageCode: languageCode)
            }
            return provider
        }
    }
}
