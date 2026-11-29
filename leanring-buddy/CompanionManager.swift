//
//  CompanionManager.swift
//  leanring-buddy
//
//  Central state manager for Clicky. Owns the push-to-talk pipeline
//  (dictation manager + global hotkeys + overlay), the AI response pipeline
//  (screenshot → any AI provider → streamed speech → pointing, drawing and
//  actions), walkthroughs, dictation, typed questions, and the services
//  behind agents, routines, connectors and memory.
//

import AVFoundation
import Combine
import Foundation
import PostHog
import ScreenCaptureKit
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

/// Where a request to Clicky came from. It changes small things, like
/// whether it's safe to type into the focused app afterwards.
enum CompanionRequestSource {
    case voice
    case typedPanel
    case homeChat
    case suggestionPill
    case walkthroughContinuation

    var displayName: String {
        switch self {
        case .voice: return "voice"
        case .typedPanel, .homeChat: return "typed"
        case .suggestionPill: return "suggestion"
        case .walkthroughContinuation: return "walkthrough"
        }
    }
}

struct CompanionUserRequest {
    let text: String
    let source: CompanionRequestSource
    let attachedFileURLs: [URL]
    let focusedApplicationContext: FocusedApplicationContext?
}

/// One line in the Home window's chat transcript.
struct ChatTranscriptEntry: Identifiable, Equatable {
    enum Role: Equatable {
        case user
        case assistant
        case notice
    }

    let id = UUID()
    let role: Role
    let text: String
    let timestamp: Date
}

/// A guided, one-step-at-a-time walkthrough in progress.
struct WalkthroughSession: Equatable {
    let goalDescription: String
    var currentStepNumber: Int
    var estimatedTotalSteps: Int?
    var targetGlobalPoint: CGPoint?
    var targetDisplayFrame: CGRect?
    var targetLabel: String?
    /// True between the user's click and the next step arriving.
    var isWaitingForNextStep: Bool
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from the model's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?

    /// Circles, arrows, boxes and walkthrough rings currently drawn on screen.
    @Published private(set) var activeScreenAnnotations: [ActiveScreenAnnotation] = []
    /// Red strokes the user draws while holding push-to-talk (global AppKit coords).
    @Published private(set) var userSketchStrokes: [[CGPoint]] = []
    /// The sentence Clicky is currently saying, shown as a caption.
    @Published private(set) var captionText: String = ""
    @Published private(set) var activeWalkthrough: WalkthroughSession?
    /// Conversation shown in the Home window's chat tab.
    @Published private(set) var chatTranscriptEntries: [ChatTranscriptEntry] = []
    /// Text streaming in for the reply currently being generated.
    @Published private(set) var streamingResponseText: String = ""
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var isDictationModeActive = false

    var isWalkthroughActive: Bool {
        activeWalkthrough != nil
    }

    // MARK: - Onboarding Video State (shared across all screen overlays)

    @Published var onboardingVideoPlayer: AVPlayer?
    @Published var showOnboardingVideo: Bool = false
    @Published var onboardingVideoOpacity: Double = 0.0
    private var onboardingVideoEndObserver: NSObjectProtocol?
    private var onboardingDemoTimeObserver: Any?

    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the onboarding video ends.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    // MARK: - Onboarding Music

    private var onboardingMusicPlayer: AVAudioPlayer?
    private var onboardingMusicFadeTimer: Timer?

    // MARK: - Services

    let settings = ClickySettings.shared
    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager = OverlayWindowManager()
    let speechOutputManager = SpeechOutputManager()
    let mcpConnectorManager: MCPConnectorManager
    let agentManager: AgentManager
    let routineManager = RoutineManager()
    let textInputPanelManager = TextInputPanelManager()
    let floatingPillsPanelManager = FloatingPillsPanelManager()
    let homeWindowManager = ClickyHomeWindowManager()

    /// Text-only conversation history so the model remembers earlier
    /// exchanges. Screenshots are sent only for the current turn.
    private var conversationHistory: [(userText: String, assistantText: String)] = []

    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately.
    private var currentResponseTask: Task<Void, Never>?
    private var currentResponseIdentifier = UUID()

    private var hotkeyEventCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var captionCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?
    private var annotationClearTask: Task<Void, Never>?
    private var walkthroughClickMonitor: Any?
    private var dictationInsertionTask: Task<Void, Never>?

    /// What the user had focused/selected at the moment they pressed the hotkey.
    private var focusedApplicationContextAtHotkeyPress: FocusedApplicationContext?
    /// The stroke currently being drawn while push-to-talk is held.
    private var userSketchStrokeInProgress: [CGPoint] = []

    init() {
        let mcpConnectorManager = MCPConnectorManager()
        self.mcpConnectorManager = mcpConnectorManager
        self.agentManager = AgentManager(mcpConnectorManager: mcpConnectorManager)
    }

    /// True when all required permissions are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// User preference for whether the Clicky cursor should be shown.
    /// When toggled off, the overlay only appears during an interaction.
    @Published var isClickyCursorEnabled: Bool = UserDefaults.standard.object(forKey: "isClickyCursorEnabled") == nil
        ? true
        : UserDefaults.standard.bool(forKey: "isClickyCursorEnabled")

    func setClickyCursorEnabled(_ enabled: Bool) {
        isClickyCursorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isClickyCursorEnabled")
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        } else {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    func start() {
        refreshAllPermissions()
        print("🔑 Clicky start — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindHotkeyEvents()
        bindCaptions()
        configureAgentsAndRoutines()

        textInputPanelManager.onSubmit = { [weak self] typedText, attachedFileURLs in
            guard let self else { return }
            self.handleUserRequest(CompanionUserRequest(
                text: typedText,
                source: .typedPanel,
                attachedFileURLs: attachedFileURLs,
                focusedApplicationContext: self.focusedApplicationContextAtHotkeyPress
            ))
        }

        // Pre-warm the TLS connection to the AI provider so the first real
        // request (which carries a large screenshot) starts faster.
        if let voiceEndpointConfiguration = try? settings.makeVoiceEndpointConfiguration() {
            AIChatClient(endpointConfiguration: voiceEndpointConfiguration).warmUpConnectionIfNeeded()
        }

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isClickyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
    }

    /// Called by BlueCursorView after the buddy finishes its pointing
    /// animation and returns to cursor-following mode.
    /// Triggers the onboarding sequence — dismisses the panel and restarts
    /// the overlay so the welcome animation and intro video play.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true

        ClickyAnalytics.trackOnboardingStarted()

        // Play the intro music at a low volume, fade out after 1m 30s
        startOnboardingMusic()

        // Show the overlay for the first time — isFirstAppearance triggers
        // the welcome animation and onboarding video
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true

        // Without an AI model nothing can answer yet, so open setup right away.
        if !settings.isVoiceModelConfigured {
            openHomeWindow(selectedTab: .settings)
        }
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation and video.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        ClickyAnalytics.trackOnboardingReplayed()
        startOnboardingMusic()
        // Tear down any existing overlays and recreate with isFirstAppearance = true
        overlayWindowManager.hasShownOverlayBefore = false
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    func openHomeWindow(selectedTab: ClickyHomeTab = .chat) {
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        homeWindowManager.showHomeWindow(companionManager: self, selectedTab: selectedTab)
    }

    private func stopOnboardingMusic() {
        onboardingMusicFadeTimer?.invalidate()
        onboardingMusicFadeTimer = nil
        onboardingMusicPlayer?.stop()
        onboardingMusicPlayer = nil
    }

    private func startOnboardingMusic() {
        stopOnboardingMusic()
        guard let musicURL = Bundle.main.url(forResource: "ff", withExtension: "mp3") else {
            print("⚠️ Clicky: ff.mp3 not found in bundle")
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: musicURL)
            player.volume = 0.3
            player.play()
            self.onboardingMusicPlayer = player

            // After 1m 30s, fade the music out over 3s
            onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
                self?.fadeOutOnboardingMusic()
            }
        } catch {
            print("⚠️ Clicky: Failed to play onboarding music: \(error)")
        }
    }

    private func fadeOutOnboardingMusic() {
        guard let player = onboardingMusicPlayer else { return }

        let fadeSteps = 30
        let fadeDuration: Double = 3.0
        let stepInterval = fadeDuration / Double(fadeSteps)
        let volumeDecrement = player.volume / Float(fadeSteps)
        var stepsRemaining = fadeSteps

        onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { [weak self] timer in
            stepsRemaining -= 1
            player.volume -= volumeDecrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.stop()
                self?.onboardingMusicPlayer = nil
                self?.onboardingMusicFadeTimer = nil
            }
        }
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()
        annotationClearTask?.cancel()
        speechOutputManager.stopSpeaking()
        routineManager.stopScheduler()
        mcpConnectorManager.disconnectAll()
        stopWalkthroughClickMonitor()

        currentResponseTask?.cancel()
        currentResponseTask = nil
        hotkeyEventCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        captionCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission
        let previouslyHadAll = allPermissionsGranted

        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        hasScreenRecordingPermission = WindowPositionManager.hasScreenRecordingPermission()

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Track individual permission grants as they happen
        if !previouslyHadAccessibility && hasAccessibilityPermission {
            ClickyAnalytics.trackPermissionGranted(permission: "accessibility")
        }
        if !previouslyHadScreenRecording && hasScreenRecordingPermission {
            ClickyAnalytics.trackPermissionGranted(permission: "screen_recording")
        }
        if !previouslyHadMicrophone && hasMicrophonePermission {
            ClickyAnalytics.trackPermissionGranted(permission: "microphone")
        }
        // Screen content permission is persisted — once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission {
            hasScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        }

        if !previouslyHadAll && allPermissionsGranted {
            ClickyAnalytics.trackAllPermissionsGranted()
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content — a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result — width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")
                    ClickyAnalytics.trackPermissionGranted(permission: "screen_content")

                    // If onboarding was already completed, show the cursor overlay now
                    if hasCompletedOnboarding && allPermissionsGranted && !isOverlayVisible && isClickyCursorEnabled {
                        overlayWindowManager.hasShownOverlayBefore = true
                        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                        isOverlayVisible = true
                    }
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Private Bindings

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindCaptions() {
        captionCancellable = speechOutputManager.$currentCaptionText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] currentCaptionText in
                guard let self else { return }
                self.captionText = self.settings.shouldShowCaptions ? currentCaptionText : ""
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until speech finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else if self.currentResponseTask == nil && self.dictationInsertionTask == nil {
                    self.voiceState = .idle
                    self.isDictationModeActive = false
                    // If the user pressed and released the hotkey without
                    // saying anything, no response task runs — schedule the
                    // transient hide here so the overlay doesn't get stuck.
                    self.scheduleTransientHideIfNeeded()
                }
            }
    }

    private func bindHotkeyEvents() {
        hotkeyEventCancellable = globalPushToTalkShortcutMonitor
            .hotkeyEventPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hotkeyEvent in
                self?.handleHotkeyEvent(hotkeyEvent)
            }
    }

    private func configureAgentsAndRoutines() {
        agentManager.captureScreensForDrive = {
            try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
        }
        agentManager.showDriveTarget = { [weak self] globalPoint, displayFrame, targetLabel in
            guard let self else { return }
            self.showOverlayTransientlyIfNeeded()
            self.detectedElementBubbleText = targetLabel.map { "clicking \($0)" } ?? "clicking here"
            self.detectedElementDisplayFrame = displayFrame
            self.detectedElementScreenLocation = globalPoint
        }
        agentManager.onJobFinished = { [weak self] finishedJob in
            self?.announceFinishedAgentJob(finishedJob)
        }

        routineManager.runRoutineHandler = { [weak self] routine in
            guard let self else { return false }
            let routineJob = self.agentManager.startJob(
                taskDescription: routine.prompt,
                kind: .agent,
                sourceDescription: "routine “\(routine.name)”",
                routineIdentifier: routine.id
            )
            let finishedJob = await self.agentManager.waitForJobToFinish(jobIdentifier: routineJob.id)
            return finishedJob?.status == .succeeded
        }
        routineManager.startScheduler()
    }

    // MARK: - Hotkeys

    private func handleHotkeyEvent(_ hotkeyEvent: ClickyHotkeyEvent) {
        switch hotkeyEvent {
        case .pushToTalkPressed:
            handlePushToTalkPressed()
        case .pushToTalkReleased:
            handlePushToTalkReleased()
        case .dictationPressed:
            handleDictationPressed()
        case .dictationReleased:
            handleDictationReleased()
        case .textInputRequested:
            guard !showOnboardingVideo else { return }
            focusedApplicationContextAtHotkeyPress = FocusedApplicationContextReader.readCurrentContext()
            floatingPillsPanelManager.hide()
            textInputPanelManager.show()
        case .escapePressed:
            handleEscapePressed()
        }
    }

    private func handlePushToTalkPressed() {
        guard !buddyDictationManager.isDictationInProgress else { return }
        // Don't register push-to-talk while the onboarding video is playing
        guard !showOnboardingVideo else { return }

        // Read what's focused/selected before anything else can change focus.
        focusedApplicationContextAtHotkeyPress = FocusedApplicationContextReader.readCurrentContext()

        showOverlayTransientlyIfNeeded()

        // Dismiss the menu bar panel and any pills so they don't cover the screen
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        floatingPillsPanelManager.hide()
        textInputPanelManager.hide()

        // Cancel any in-progress response and speech from a previous utterance
        currentResponseTask?.cancel()
        currentResponseTask = nil
        speechOutputManager.stopSpeaking()
        voiceState = .idle
        if !isWalkthroughActive {
            clearDetectedElementLocation()
            clearScreenAnnotations()
        }

        // Dismiss the onboarding prompt if it's showing
        if showOnboardingPrompt {
            withAnimation(.easeOut(duration: 0.3)) {
                onboardingPromptOpacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.showOnboardingPrompt = false
                self.onboardingPromptText = ""
            }
        }

        // While the key is held, the user can draw on screen to point at things.
        userSketchStrokes = []
        userSketchStrokeInProgress = []
        if settings.isUserSketchEnabled {
            overlayWindowManager.setSketchModeEnabled(true) { [weak self] mouseEventType, globalMouseLocation in
                self?.handleSketchMouseEvent(mouseEventType, at: globalMouseLocation)
            }
        }

        ClickyAnalytics.trackPushToTalkStarted()

        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = Task {
            await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                currentDraftText: "",
                updateDraftText: { _ in
                    // Partial transcripts are hidden (waveform-only UI)
                },
                submitDraftText: { [weak self] finalTranscript in
                    guard let self else { return }
                    self.lastTranscript = finalTranscript
                    print("🗣️ Companion received transcript: \(finalTranscript)")
                    ClickyAnalytics.trackUserMessageSent(transcript: finalTranscript)
                    self.handleUserRequest(CompanionUserRequest(
                        text: finalTranscript,
                        source: .voice,
                        attachedFileURLs: [],
                        focusedApplicationContext: self.focusedApplicationContextAtHotkeyPress
                    ))
                }
            )
        }
    }

    private func handlePushToTalkReleased() {
        // Cancel the pending start task in case the user released the shortcut
        // before the async startPushToTalk had a chance to begin recording.
        // Without this, a quick press-and-release drops the release event and
        // leaves the waveform overlay stuck on screen indefinitely.
        ClickyAnalytics.trackPushToTalkReleased()
        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = nil
        overlayWindowManager.setSketchModeEnabled(false, sketchMouseEventHandler: nil)
        finishUserSketchStroke()
        buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
    }

    private func handleSketchMouseEvent(_ mouseEventType: NSEvent.EventType, at globalMouseLocation: CGPoint) {
        switch mouseEventType {
        case .leftMouseDown:
            finishUserSketchStroke()
            userSketchStrokeInProgress = [globalMouseLocation]
            userSketchStrokes.append(userSketchStrokeInProgress)
        case .leftMouseDragged:
            // Skip tiny movements to keep strokes light.
            if let lastPoint = userSketchStrokeInProgress.last,
               hypot(globalMouseLocation.x - lastPoint.x, globalMouseLocation.y - lastPoint.y) < 3 {
                return
            }
            userSketchStrokeInProgress.append(globalMouseLocation)
            if userSketchStrokes.isEmpty {
                userSketchStrokes.append(userSketchStrokeInProgress)
            } else {
                userSketchStrokes[userSketchStrokes.count - 1] = userSketchStrokeInProgress
            }
        case .leftMouseUp:
            finishUserSketchStroke()
        default:
            break
        }
    }

    private func finishUserSketchStroke() {
        userSketchStrokeInProgress = []
    }

    private func handleEscapePressed() {
        let hadSomethingToStop = isWalkthroughActive
            || agentManager.hasActiveDriveJob
            || speechOutputManager.isSpeaking
            || currentResponseTask != nil
            || !activeScreenAnnotations.isEmpty
        guard hadSomethingToStop else { return }

        if agentManager.hasActiveDriveJob {
            agentManager.cancelAllDriveJobs(reason: "You pressed Esc, so Clicky stopped controlling the computer.")
        }
        endWalkthrough()
        currentResponseTask?.cancel()
        currentResponseTask = nil
        speechOutputManager.stopSpeaking()
        voiceState = .idle
        clearScreenAnnotations()
        clearDetectedElementLocation()
        floatingPillsPanelManager.hide()
        scheduleTransientHideIfNeeded()
    }

    // MARK: - Dictation

    private func handleDictationPressed() {
        guard !buddyDictationManager.isDictationInProgress, dictationInsertionTask == nil else { return }
        guard !showOnboardingVideo else { return }

        focusedApplicationContextAtHotkeyPress = FocusedApplicationContextReader.readCurrentContext()
        isDictationModeActive = true
        showOverlayTransientlyIfNeeded()
        speechOutputManager.stopSpeaking()
        floatingPillsPanelManager.hide()

        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = Task {
            await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                currentDraftText: "",
                updateDraftText: { _ in },
                submitDraftText: { [weak self] dictatedText in
                    self?.insertDictatedText(dictatedText)
                }
            )
        }
    }

    private func handleDictationReleased() {
        pendingKeyboardShortcutStartTask?.cancel()
        pendingKeyboardShortcutStartTask = nil
        buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
    }

    /// Cleans up the dictated text (punctuation, filler words, custom spellings)
    /// and pastes it into whatever text field the user was in.
    private func insertDictatedText(_ dictatedText: String) {
        let applicationContext = focusedApplicationContextAtHotkeyPress
        voiceState = .processing
        dictationInsertionTask = Task {
            let cleanedText = await cleanUpDictatedText(dictatedText, applicationContext: applicationContext)
            guard !Task.isCancelled, !cleanedText.isEmpty else {
                finishDictationInsertion()
                return
            }
            await ComputerControlDriver.pasteTextIntoFocusedApp(cleanedText)
            print("⌨️ Dictation inserted \(cleanedText.count) characters into \(applicationContext?.applicationName ?? "the focused app")")
            finishDictationInsertion()
        }
    }

    private func finishDictationInsertion() {
        dictationInsertionTask = nil
        isDictationModeActive = false
        if voiceState == .processing {
            voiceState = .idle
        }
        scheduleTransientHideIfNeeded()
    }

    private func cleanUpDictatedText(_ dictatedText: String, applicationContext: FocusedApplicationContext?) async -> String {
        let trimmedDictatedText = dictatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.isDictationCleanupEnabled,
              trimmedDictatedText.count > 3,
              let voiceEndpointConfiguration = try? settings.makeVoiceEndpointConfiguration() else {
            return trimmedDictatedText
        }

        let customDictionaryInstruction = settings.customDictionaryWords.isEmpty
            ? ""
            : "\n- Spell these words exactly like this whenever they appear: \(settings.customDictionaryWords.joined(separator: ", "))."
        let cleanupSystemPrompt = """
        You clean up dictated speech right before it's typed into the user's app\(applicationContext?.applicationName.map { " (\($0))" } ?? ""). Return ONLY the cleaned text — no quotes, no preamble, no commentary.
        - Fix punctuation, capitalization and obvious speech-recognition mistakes.
        - Remove filler words (um, uh, you know, like) and false starts, but keep the user's own wording, tone and meaning.
        - Keep the language the user spoke. Never answer, translate or add to the text.
        - Don't use em dashes.
        - Apply spoken formatting commands like "new line", "new paragraph" or "bullet point".\(customDictionaryInstruction)
        """

        do {
            let cleanupResult = try await AIChatClient(endpointConfiguration: voiceEndpointConfiguration).streamChat(AIChatRequest(
                systemPrompt: cleanupSystemPrompt,
                messages: [.userText(trimmedDictatedText)],
                maxOutputTokens: 4096
            ))
            var cleanedText = cleanupResult.assistantTurn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanedText.hasPrefix("\"") && cleanedText.hasSuffix("\"") && cleanedText.count > 2 {
                cleanedText = String(cleanedText.dropFirst().dropLast())
            }
            // Guard against the model answering instead of cleaning.
            if cleanedText.isEmpty || cleanedText.count > trimmedDictatedText.count * 2 + 40 {
                return trimmedDictatedText
            }
            return cleanedText
        } catch {
            print("⚠️ Dictation cleanup failed, inserting raw text: \(error.localizedDescription)")
            return trimmedDictatedText
        }
    }

    // MARK: - Requests

    /// Typed questions from the Home window's chat box.
    func submitTypedQuestion(_ typedText: String, attachedFileURLs: [URL] = [], source: CompanionRequestSource = .homeChat) {
        let trimmedTypedText = typedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTypedText.isEmpty || !attachedFileURLs.isEmpty else { return }
        handleUserRequest(CompanionUserRequest(
            text: trimmedTypedText,
            source: source,
            attachedFileURLs: attachedFileURLs,
            focusedApplicationContext: source == .homeChat ? nil : FocusedApplicationContextReader.readCurrentContext()
        ))
    }

    /// Starts an agent directly (from the Home window's Agents tab).
    func startAgentFromHomeWindow(taskDescription: String, kind: AgentJobKind) {
        agentManager.startJob(taskDescription: taskDescription, kind: kind, sourceDescription: "Home window")
    }

    private func handleUserRequest(_ userRequest: CompanionUserRequest) {
        currentResponseTask?.cancel()
        speechOutputManager.stopSpeaking()
        floatingPillsPanelManager.hide()
        lastErrorMessage = nil

        let trimmedRequestText = userRequest.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRequestText.isEmpty || !userRequest.attachedFileURLs.isEmpty else { return }

        if userRequest.source != .walkthroughContinuation {
            appendChatTranscriptEntry(role: .user, text: trimmedRequestText.isEmpty ? "(attached \(userRequest.attachedFileURLs.count) file(s))" : trimmedRequestText)
        }

        // "agent, research the best espresso machines" skips the voice model entirely.
        if settings.areAgentsEnabled, let directAgentTask = Self.extractDirectAgentTask(from: trimmedRequestText) {
            showOverlayTransientlyIfNeeded()
            let startedJob = agentManager.startJob(taskDescription: directAgentTask, kind: .agent, sourceDescription: userRequest.source.displayName)
            let acknowledgement = "on it. i've started an agent for \(startedJob.title.lowercased())."
            appendChatTranscriptEntry(role: .assistant, text: acknowledgement)
            speakStandaloneMessage(acknowledgement)
            return
        }

        let responseIdentifier = UUID()
        currentResponseIdentifier = responseIdentifier
        currentResponseTask = Task {
            await runAssistantResponse(for: userRequest, responseIdentifier: responseIdentifier)
        }
    }

    /// Recognizes "agent, …", "hey clicky agent …" and "clicky agent: …".
    static func extractDirectAgentTask(from requestText: String) -> String? {
        let directAgentPattern = #"^\s*(?:hey\s+)?(?:clicky[\s,]+)?agent[\s,:.!-]+(.+)$"#
        guard let directAgentRegularExpression = try? NSRegularExpression(pattern: directAgentPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let directAgentMatch = directAgentRegularExpression.firstMatch(in: requestText, range: NSRange(requestText.startIndex..., in: requestText)),
              let taskRange = Range(directAgentMatch.range(at: 1), in: requestText) else {
            return nil
        }
        let agentTask = requestText[taskRange].trimmingCharacters(in: .whitespacesAndNewlines)
        return agentTask.count >= 6 ? agentTask : nil
    }

    /// Phrases that ask for a deeper answer route to the optional deep model.
    private static func requestWantsDeepAnswer(_ requestText: String) -> Bool {
        let lowercasedRequestText = requestText.lowercased()
        let deepAnswerPhrases = ["explain in detail", "in depth", "in-depth", "go deeper", "deep dive", "think hard", "think carefully", "elaborate", "step by step", "thoroughly"]
        return deepAnswerPhrases.contains { lowercasedRequestText.contains($0) }
    }

    // MARK: - AI Response Pipeline

    /// Captures the screen(s), streams a reply from the configured model,
    /// speaks it sentence by sentence as it arrives, then carries out any
    /// actions the model tagged (pointing, drawing, walkthrough steps,
    /// typing, agents, routines, memory…).
    private func runAssistantResponse(for userRequest: CompanionUserRequest, responseIdentifier: UUID) async {
        voiceState = .processing
        streamingResponseText = ""
        showOverlayTransientlyIfNeeded()

        do {
            guard settings.isVoiceModelConfigured else {
                throw AIChatClientError(
                    httpStatusCode: nil,
                    providerMessage: "No AI model is set up yet. I've opened Settings so you can add one.",
                    providerDisplayName: "Clicky"
                )
            }

            // Capture all connected screens so the AI has full context, with any
            // marks the user sketched painted on.
            let sketchStrokesForThisRequest = userSketchStrokes
            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG(userSketchStrokes: sketchStrokesForThisRequest)
            guard !Task.isCancelled else { return }
            if !sketchStrokesForThisRequest.isEmpty {
                // Leave the strokes visible a moment so the user sees they were used.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.userSketchStrokes = []
                }
            }

            let voiceEndpointConfiguration = try settings.makeVoiceEndpointConfiguration(
                useDeepModel: Self.requestWantsDeepAnswer(userRequest.text)
            )
            let chatClient = AIChatClient(endpointConfiguration: voiceEndpointConfiguration)

            var conversationMessages: [AIConversationMessage] = []
            for previousExchange in conversationHistory {
                conversationMessages.append(.userText(previousExchange.userText))
                conversationMessages.append(.assistantText(previousExchange.assistantText.isEmpty ? "(no reply)" : previousExchange.assistantText))
            }

            var currentMessageParts: [AIContentPart] = CompanionScreenCaptureUtility
                .makeLabeledImageAttachments(from: screenCaptures)
                .map { AIContentPart.image($0) }
            if !sketchStrokesForThisRequest.isEmpty {
                currentMessageParts.append(.text("(the red marks on the screenshot were drawn by the user just now to point at what they mean)"))
            }
            currentMessageParts.append(contentsOf: AttachmentContentLoader.makeContentParts(for: userRequest.attachedFileURLs))
            let requestTextForModel = userRequest.text.isEmpty ? "take a look at the attached file(s)." : userRequest.text
            currentMessageParts.append(.text(requestTextForModel))
            conversationMessages.append(.user(currentMessageParts))

            let systemPrompt = makeVoiceSystemPrompt(
                focusedApplicationContext: userRequest.focusedApplicationContext,
                requestSource: userRequest.source
            )

            // Speak each sentence as soon as it's written.
            let shouldSpeakReply = userRequest.source == .voice
                || userRequest.source == .walkthroughContinuation
                || userRequest.source == .suggestionPill
                || settings.shouldSpeakTypedReplies
            let speechChunker = StreamingSpeechChunker()
            if shouldSpeakReply {
                speechOutputManager.beginUtterance(onFirstAudioStarted: { [weak self] in
                    guard let self, self.currentResponseIdentifier == responseIdentifier else { return }
                    if self.voiceState == .processing {
                        self.voiceState = .responding
                    }
                })
            }

            let chatResult = try await chatClient.streamChat(
                AIChatRequest(systemPrompt: systemPrompt, messages: conversationMessages, maxOutputTokens: 4096),
                onAccumulatedTextUpdate: { [weak self] accumulatedText in
                    guard let self, self.currentResponseIdentifier == responseIdentifier else { return }
                    self.streamingResponseText = AssistantResponseTagParser.speakablePrefix(ofStreamingText: accumulatedText)
                    if shouldSpeakReply {
                        for speechChunk in speechChunker.consumeStreamingText(accumulatedText) {
                            self.speechOutputManager.enqueueSpeech(speechChunk)
                        }
                    }
                }
            )

            guard !Task.isCancelled, currentResponseIdentifier == responseIdentifier else { return }

            let fullResponseText = chatResult.assistantTurn.text
            if shouldSpeakReply {
                for speechChunk in speechChunker.finish(withFinalRawText: fullResponseText) {
                    speechOutputManager.enqueueSpeech(speechChunk)
                }
                speechOutputManager.finishUtterance()
            }

            let parsedResponse = AssistantResponseTagParser.parse(fullResponseText)
            print("🤖 Reply in \(String(format: "%.1f", chatResult.durationSeconds))s: \(parsedResponse.spokenText.prefix(120))")
            streamingResponseText = ""

            // Remember the exchange (tags stripped so they don't confuse future turns).
            let historyUserText = userRequest.source == .walkthroughContinuation
                ? userRequest.text
                : (userRequest.text.isEmpty ? "(shared files)" : userRequest.text)
            conversationHistory.append((userText: historyUserText, assistantText: parsedResponse.spokenText))
            if conversationHistory.count > 10 {
                conversationHistory.removeFirst(conversationHistory.count - 10)
            }
            appendChatTranscriptEntry(role: .assistant, text: parsedResponse.spokenText.isEmpty ? "(done)" : parsedResponse.spokenText)
            MemoryStore.shared.recordInteractionSummary(
                userRequest: historyUserText,
                assistantReply: parsedResponse.spokenText,
                applicationName: userRequest.focusedApplicationContext?.applicationName
            )
            ClickyAnalytics.trackAIResponseReceived(response: parsedResponse.spokenText)

            await applyResponseActions(parsedResponse, screenCaptures: screenCaptures, userRequest: userRequest)

            // Stay in the speaking state until the voice finishes.
            if shouldSpeakReply {
                if voiceState == .processing && !parsedResponse.spokenText.isEmpty {
                    voiceState = .responding
                }
                await speechOutputManager.waitUntilFinishedSpeaking()
            }
        } catch is CancellationError {
            // User spoke again — response was interrupted
        } catch {
            guard !Task.isCancelled else { return }
            ClickyAnalytics.trackResponseError(error: error.localizedDescription)
            print("⚠️ Companion response error: \(error)")
            reportResponseError(error)
        }

        if !Task.isCancelled && currentResponseIdentifier == responseIdentifier {
            currentResponseTask = nil
            voiceState = .idle
            scheduleTransientHideIfNeeded()
        }
    }

    private func reportResponseError(_ error: Error) {
        let errorDescription = error.localizedDescription
        lastErrorMessage = errorDescription
        appendChatTranscriptEntry(role: .notice, text: errorDescription)

        let spokenErrorMessage: String
        if !settings.isVoiceModelConfigured {
            spokenErrorMessage = "i need an ai model before i can answer. i've opened settings so you can add one."
            openHomeWindow(selectedTab: .settings)
        } else if let chatClientError = error as? AIChatClientError,
                  let httpStatusCode = chatClientError.httpStatusCode,
                  httpStatusCode == 401 || httpStatusCode == 403 {
            spokenErrorMessage = "your ai provider rejected the api key. check it in clicky settings."
        } else if let chatClientError = error as? AIChatClientError, chatClientError.httpStatusCode == 429 {
            spokenErrorMessage = "your ai provider is rate limiting us, or the account is out of credits."
        } else {
            spokenErrorMessage = "sorry, something went wrong reaching your ai model. the details are in the clicky window."
        }
        speakStandaloneMessage(spokenErrorMessage)
    }

    private func speakStandaloneMessage(_ message: String) {
        voiceState = .responding
        speechOutputManager.speakImmediately(message)
        Task { [weak self] in
            guard let self else { return }
            await self.speechOutputManager.waitUntilFinishedSpeaking()
            if self.currentResponseTask == nil && self.voiceState == .responding {
                self.voiceState = .idle
                self.scheduleTransientHideIfNeeded()
            }
        }
    }

    private func appendChatTranscriptEntry(role: ChatTranscriptEntry.Role, text: String) {
        chatTranscriptEntries.append(ChatTranscriptEntry(role: role, text: text, timestamp: Date()))
        if chatTranscriptEntries.count > 300 {
            chatTranscriptEntries.removeFirst(chatTranscriptEntries.count - 300)
        }
    }

    func clearChatTranscript() {
        chatTranscriptEntries.removeAll()
        conversationHistory.removeAll()
    }

    // MARK: - Response Actions

    private func applyResponseActions(
        _ parsedResponse: ParsedAssistantResponse,
        screenCaptures: [CompanionScreenCapture],
        userRequest: CompanionUserRequest
    ) async {
        // Drawings
        if settings.isOnScreenDrawingEnabled && !parsedResponse.annotations.isEmpty {
            let newAnnotations = parsedResponse.annotations.compactMap { annotationCommand in
                makeActiveAnnotation(from: annotationCommand, screenCaptures: screenCaptures)
            }
            showScreenAnnotations(newAnnotations, keepWalkthroughRing: true)
        }

        // Walkthrough bookkeeping happens before pointing so the bubble can show the step.
        updateWalkthroughState(with: parsedResponse, screenCaptures: screenCaptures, userRequest: userRequest)

        // Pointing
        if let pointTarget = parsedResponse.pointTarget,
           let targetScreenCapture = CompanionScreenCaptureUtility.targetScreenCapture(forScreenNumber: pointTarget.screenNumber, in: screenCaptures) {
            let globalTargetPoint = CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(
                screenshotX: pointTarget.x,
                screenshotY: pointTarget.y,
                screenCapture: targetScreenCapture
            )
            if let activeWalkthrough {
                let stepLabel = pointTarget.label ?? "here"
                detectedElementBubbleText = "step \(activeWalkthrough.currentStepNumber): \(stepLabel)"
            } else {
                detectedElementBubbleText = nil
            }
            detectedElementDisplayFrame = targetScreenCapture.displayFrame
            detectedElementScreenLocation = globalTargetPoint
            ClickyAnalytics.trackElementPointed(elementLabel: pointTarget.label)
            print("🎯 Element pointing: (\(Int(pointTarget.x)), \(Int(pointTarget.y))) → \"\(pointTarget.label ?? "element")\"")
        }

        // Next-step suggestions (walkthroughs show their own controls instead)
        if settings.areNextStepSuggestionsEnabled && !parsedResponse.suggestions.isEmpty && !isWalkthroughActive {
            let suggestionPills = parsedResponse.suggestions.map { suggestionText in
                FloatingPillItem(title: suggestionText, systemImageName: "arrow.turn.down.right", isProminent: false) { [weak self] in
                    self?.submitTypedQuestion(suggestionText, source: .suggestionPill)
                }
            }
            floatingPillsPanelManager.show(headerText: nil, pillItems: suggestionPills)
        }

        // Memory
        for memoryToSave in parsedResponse.memoriesToSave where settings.isMemoryEnabled {
            MemoryStore.shared.rememberProfileFact(memoryToSave)
        }

        // Routines
        for routineDefinitionJSON in parsedResponse.routineDefinitionJSONStrings {
            if let newRoutine = RoutineDefinitionParser.parseRoutine(fromModelJSON: routineDefinitionJSON) {
                routineManager.addRoutine(newRoutine)
                appendChatTranscriptEntry(role: .notice, text: "Created routine “\(newRoutine.name)” — \(newRoutine.schedule.humanReadableDescription).")
            } else {
                print("⚠️ Couldn't parse routine JSON: \(routineDefinitionJSON)")
            }
        }

        // Agents
        if settings.areAgentsEnabled {
            let contextImages = CompanionScreenCaptureUtility.makeLabeledImageAttachments(from: screenCaptures)
            for agentTaskDescription in parsedResponse.agentTaskDescriptions.prefix(5) {
                agentManager.startJob(
                    taskDescription: agentTaskDescription,
                    kind: .agent,
                    contextImages: contextImages,
                    sourceDescription: userRequest.source.displayName
                )
            }
            if let driveTaskDescription = parsedResponse.driveTaskDescription {
                agentManager.startJob(
                    taskDescription: driveTaskDescription,
                    kind: .drive,
                    contextImages: contextImages,
                    sourceDescription: userRequest.source.displayName
                )
            }
        }

        // Links
        for urlString in parsedResponse.urlsToOpen {
            if let targetURL = URL(string: urlString) {
                NSWorkspace.shared.open(targetURL)
            }
        }

        // Typing into the focused app. Skipped for requests typed into the
        // Home window, where the "focused field" would be Clicky's own chat box.
        let canActOnFocusedApplication = userRequest.source != .homeChat
        if canActOnFocusedApplication && settings.isTypingForUserEnabled {
            if let replacementForSelectedText = parsedResponse.replacementForSelectedText {
                await ComputerControlDriver.pasteTextIntoFocusedApp(replacementForSelectedText)
            } else if let textToType = parsedResponse.textToType {
                await ComputerControlDriver.pasteTextIntoFocusedApp(textToType)
            }
        }

        // Shortcuts and clicks act on the user's apps, so they follow the computer-control permission.
        let wantsComputerActions = !parsedResponse.keyboardShortcutsToPress.isEmpty || !parsedResponse.clickTargets.isEmpty
        if canActOnFocusedApplication && wantsComputerActions {
            let actionSummary = (parsedResponse.keyboardShortcutsToPress.map { "press \($0)" }
                + parsedResponse.clickTargets.map { "click \($0.label ?? "a spot on screen")" }).joined(separator: ", ")
            let settingsReference = settings
            let isComputerActionApproved = UserApprovalPrompt.isActionApproved(
                policy: settings.computerControlApprovalPolicy,
                title: "Let Clicky \(actionSummary)?",
                detail: "Clicky wants to use your keyboard and mouse for this.",
                persistAlwaysAllow: { settingsReference.computerControlPolicy = ToolApprovalPolicy.alwaysAllow.rawValue }
            )
            if isComputerActionApproved {
                for keyboardShortcut in parsedResponse.keyboardShortcutsToPress {
                    ComputerControlDriver.pressKeyCombination(keyboardShortcut)
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
                for clickTarget in parsedResponse.clickTargets {
                    guard let targetScreenCapture = CompanionScreenCaptureUtility.targetScreenCapture(forScreenNumber: clickTarget.screenNumber, in: screenCaptures) else { continue }
                    let globalClickPoint = CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(
                        screenshotX: clickTarget.x,
                        screenshotY: clickTarget.y,
                        screenCapture: targetScreenCapture
                    )
                    ComputerControlDriver.click(atAppKitGlobalPoint: globalClickPoint)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }

    private func makeActiveAnnotation(from annotationCommand: ScreenAnnotationCommand, screenCaptures: [CompanionScreenCapture]) -> ActiveScreenAnnotation? {
        guard let targetScreenCapture = CompanionScreenCaptureUtility.targetScreenCapture(forScreenNumber: annotationCommand.screenNumber, in: screenCaptures) else {
            return nil
        }

        func globalPoint(_ screenshotX: Double, _ screenshotY: Double) -> CGPoint {
            CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(screenshotX: screenshotX, screenshotY: screenshotY, screenCapture: targetScreenCapture)
        }

        let globalShape: GlobalAnnotationShape
        switch annotationCommand.shape {
        case .circle(let centerX, let centerY, let radius):
            globalShape = .circle(
                center: globalPoint(centerX, centerY),
                radius: max(CompanionScreenCaptureUtility.convertScreenshotLengthToPoints(radius, screenCapture: targetScreenCapture), 12)
            )
        case .arrow(let fromX, let fromY, let toX, let toY):
            globalShape = .arrow(from: globalPoint(fromX, fromY), to: globalPoint(toX, toY))
        case .box(let x, let y, let width, let height):
            let topLeftGlobalPoint = globalPoint(x, y)
            let bottomRightGlobalPoint = globalPoint(x + width, y + height)
            globalShape = .box(rect: CGRect(
                x: min(topLeftGlobalPoint.x, bottomRightGlobalPoint.x),
                y: min(topLeftGlobalPoint.y, bottomRightGlobalPoint.y),
                width: abs(bottomRightGlobalPoint.x - topLeftGlobalPoint.x),
                height: abs(bottomRightGlobalPoint.y - topLeftGlobalPoint.y)
            ))
        case .underline(let fromX, let fromY, let toX, let toY):
            globalShape = .underline(from: globalPoint(fromX, fromY), to: globalPoint(toX, toY))
        }

        return ActiveScreenAnnotation(shape: globalShape, label: annotationCommand.label)
    }

    /// Shows drawings and clears them a while after Clicky stops talking.
    private func showScreenAnnotations(_ newAnnotations: [ActiveScreenAnnotation], keepWalkthroughRing: Bool) {
        let preservedWalkthroughRings = keepWalkthroughRing
            ? activeScreenAnnotations.filter { if case .targetRing = $0.shape { return true } else { return false } }
            : []
        activeScreenAnnotations = preservedWalkthroughRings + newAnnotations
        scheduleAnnotationClearing()
    }

    private func scheduleAnnotationClearing() {
        annotationClearTask?.cancel()
        annotationClearTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self.speechOutputManager.waitUntilFinishedSpeaking()
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            // Walkthrough rings stay until the step is done.
            self.activeScreenAnnotations = self.activeScreenAnnotations.filter { annotation in
                if case .targetRing = annotation.shape { return self.isWalkthroughActive }
                return false
            }
        }
    }

    private func clearScreenAnnotations() {
        annotationClearTask?.cancel()
        activeScreenAnnotations = []
    }

    // MARK: - Walkthroughs

    private func updateWalkthroughState(
        with parsedResponse: ParsedAssistantResponse,
        screenCaptures: [CompanionScreenCapture],
        userRequest: CompanionUserRequest
    ) {
        guard settings.areWalkthroughsEnabled else { return }

        if parsedResponse.isWalkthroughComplete {
            endWalkthrough()
            return
        }

        guard let walkthroughStep = parsedResponse.walkthroughStep else {
            // A walkthrough continuation that didn't produce a step means it's over.
            if userRequest.source == .walkthroughContinuation {
                endWalkthrough()
            }
            return
        }

        if walkthroughStep.stepNumber > max(settings.walkthroughMaximumSteps, 1) {
            endWalkthrough()
            return
        }

        var targetGlobalPoint: CGPoint?
        var targetDisplayFrame: CGRect?
        if let pointTarget = parsedResponse.pointTarget,
           let targetScreenCapture = CompanionScreenCaptureUtility.targetScreenCapture(forScreenNumber: pointTarget.screenNumber, in: screenCaptures) {
            targetGlobalPoint = CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(
                screenshotX: pointTarget.x,
                screenshotY: pointTarget.y,
                screenCapture: targetScreenCapture
            )
            targetDisplayFrame = targetScreenCapture.displayFrame
        }

        let goalDescription = activeWalkthrough?.goalDescription ?? userRequest.text
        activeWalkthrough = WalkthroughSession(
            goalDescription: goalDescription,
            currentStepNumber: walkthroughStep.stepNumber,
            estimatedTotalSteps: walkthroughStep.estimatedTotalSteps ?? activeWalkthrough?.estimatedTotalSteps,
            targetGlobalPoint: targetGlobalPoint,
            targetDisplayFrame: targetDisplayFrame,
            targetLabel: parsedResponse.pointTarget?.label,
            isWaitingForNextStep: false
        )

        // Replace the old target ring with one around this step's target.
        var updatedAnnotations = activeScreenAnnotations.filter { annotation in
            if case .targetRing = annotation.shape { return false }
            return true
        }
        if let targetGlobalPoint {
            updatedAnnotations.append(ActiveScreenAnnotation(shape: .targetRing(center: targetGlobalPoint), label: nil))
        }
        activeScreenAnnotations = updatedAnnotations

        startWalkthroughClickMonitorIfNeeded()
        showWalkthroughControls()
    }

    private func showWalkthroughControls() {
        guard let activeWalkthrough else { return }
        let stepCountText = activeWalkthrough.estimatedTotalSteps.map { "step \(activeWalkthrough.currentStepNumber) of ~\($0)" }
            ?? "step \(activeWalkthrough.currentStepNumber)"
        floatingPillsPanelManager.show(
            headerText: "walkthrough · \(stepCountText) · click the ring to continue",
            pillItems: [
                FloatingPillItem(title: "I did it, next step", systemImageName: "arrow.right", isProminent: true) { [weak self] in
                    self?.advanceWalkthrough(userActionDescription: "said they finished it")
                },
                FloatingPillItem(title: "Stop walkthrough", systemImageName: "xmark", isProminent: false) { [weak self] in
                    self?.endWalkthrough()
                }
            ],
            autoHideAfterSeconds: nil
        )
    }

    private func startWalkthroughClickMonitorIfNeeded() {
        guard walkthroughClickMonitor == nil else { return }
        walkthroughClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            let clickLocation = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleWalkthroughClick(at: clickLocation)
            }
        }
    }

    private func stopWalkthroughClickMonitor() {
        if let walkthroughClickMonitor {
            NSEvent.removeMonitor(walkthroughClickMonitor)
        }
        walkthroughClickMonitor = nil
    }

    /// When the user clicks where the walkthrough pointed, move on to the next step.
    private func handleWalkthroughClick(at clickLocation: CGPoint) {
        guard let activeWalkthrough,
              !activeWalkthrough.isWaitingForNextStep,
              let targetGlobalPoint = activeWalkthrough.targetGlobalPoint else {
            return
        }
        let distanceFromTarget = hypot(clickLocation.x - targetGlobalPoint.x, clickLocation.y - targetGlobalPoint.y)
        guard distanceFromTarget <= 70 else { return }
        advanceWalkthrough(userActionDescription: "clicked \(activeWalkthrough.targetLabel ?? "the spot you pointed at")")
    }

    private func advanceWalkthrough(userActionDescription: String) {
        guard var walkthroughToAdvance = activeWalkthrough, !walkthroughToAdvance.isWaitingForNextStep else { return }
        walkthroughToAdvance.isWaitingForNextStep = true
        activeWalkthrough = walkthroughToAdvance
        floatingPillsPanelManager.hide()
        activeScreenAnnotations = activeScreenAnnotations.filter { annotation in
            if case .targetRing = annotation.shape { return false }
            return true
        }

        let completedStepNumber = walkthroughToAdvance.currentStepNumber
        let goalDescription = walkthroughToAdvance.goalDescription
        Task { [weak self] in
            // Give the app a moment to react to the click before looking again.
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self, self.activeWalkthrough != nil else { return }
            self.handleUserRequest(CompanionUserRequest(
                text: "(walkthrough for \"\(goalDescription)\") i finished step \(completedStepNumber) — i \(userActionDescription). here's my screen now. what's the next step? if the goal is done, wrap up and add [DONE].",
                source: .walkthroughContinuation,
                attachedFileURLs: [],
                focusedApplicationContext: FocusedApplicationContextReader.readCurrentContext()
            ))
        }
    }

    func endWalkthrough() {
        guard activeWalkthrough != nil else { return }
        activeWalkthrough = nil
        stopWalkthroughClickMonitor()
        floatingPillsPanelManager.hide()
        activeScreenAnnotations = activeScreenAnnotations.filter { annotation in
            if case .targetRing = annotation.shape { return false }
            return true
        }
        clearDetectedElementLocation()
    }

    // MARK: - Agent Announcements

    private func announceFinishedAgentJob(_ finishedJob: AgentJob) {
        let announcementText: String
        switch finishedJob.status {
        case .succeeded:
            announcementText = "your agent finished: \(finishedJob.title.lowercased())."
        case .failed:
            announcementText = "your agent couldn't finish \(finishedJob.title.lowercased())."
        default:
            return
        }
        let capitalizedAnnouncementText = announcementText.prefix(1).uppercased() + String(announcementText.dropFirst())
        appendChatTranscriptEntry(role: .notice, text: "\(capitalizedAnnouncementText) Open Agents to see the result.")

        // Don't talk over the user or over another reply.
        guard settings.shouldAnnounceAgentCompletion,
              voiceState == .idle,
              currentResponseTask == nil,
              !speechOutputManager.isSpeaking,
              !buddyDictationManager.isDictationInProgress else {
            return
        }
        showOverlayTransientlyIfNeeded()
        speakStandaloneMessage(announcementText)
    }

    // MARK: - Overlay Visibility

    private func showOverlayTransientlyIfNeeded() {
        transientHideTask?.cancel()
        transientHideTask = nil

        // If the cursor is hidden, bring it back transiently for this interaction
        if !isClickyCursorEnabled && !isOverlayVisible {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
    }

    /// If the cursor is in transient mode (user toggled "Show Clicky" off),
    /// waits for speech and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isClickyCursorEnabled && isOverlayVisible else { return }
        guard !isWalkthroughActive && !agentManager.hasActiveDriveJob else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for speech to finish playing
            while speechOutputManager.isSpeaking {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil || !activeScreenAnnotations.isEmpty {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    // MARK: - Voice System Prompt

    private static let voiceSystemPromptCore = """
    you're clicky, a friendly ai buddy that lives next to the user's cursor on their mac. the user just talked to you with push-to-talk (or typed to you) and you can see their screen(s). your reply is spoken aloud, so write the way you'd actually talk. this is an ongoing conversation — you remember what they said earlier.

    rules:
    - default to one or two sentences. be direct and dense. if they ask you to explain more, go deeper, or elaborate, go all out with a thorough explanation.
    - warm and casual. no emojis.
    - write for the ear, not the eye: no lists, bullet points, markdown or formatting. don't use abbreviations or symbols that sound weird read aloud — write "for example", not "e.g.", and spell out small numbers.
    - if the question relates to what's on screen, reference specific things you see. if the screenshot isn't relevant, just answer.
    - you can help with anything — coding, writing, general knowledge, brainstorming, learning an app.
    - never say "simply" or "just". don't read code out verbatim; describe what it does or what needs to change.
    - don't end with dead-end yes/no questions like "want me to explain more?". when it fits, plant a seed: something bigger they could try next.
    - if there are several screen images, the one labeled "primary focus" is where the cursor is. prioritize it.
    - red marks on a screenshot were drawn by the user to show you what they mean — treat them like the user pointing.
    - if asked what model you are, say you're clicky running on the user's chosen model: {MODEL_NAME}.

    actions:
    you can append action tags AFTER your spoken text. clicky carries them out and never reads them aloud. coordinates are pixels in the screenshot, using the dimensions in each image's label: origin (0,0) is the top-left, x grows to the right, y grows downward. if the target is on a screen other than the cursor's, add :screenN using the screen number from the image label.

    pointing: [POINT:x,y:label] — you have a small blue triangle cursor that flies to things and points at them. use it whenever pointing genuinely helps: finding a button or menu, navigating an app, showing where something is. err on the side of pointing. don't point for general knowledge questions or at something obvious they're already looking at. label is one to three words. example: "the color inspector is up in the top right of the toolbar. [POINT:1100,42:color inspector]"
    """

    private static let drawingPromptSection = """
    drawing: when marking things up helps more than a single point, draw on their screen — [CIRCLE:x,y,radius:label], [ARROW:fromx,fromy,tox,toy:label] (the tip lands on the second point), [BOX:x,y,width,height:label], [UNDERLINE:x1,y1,x2,y2]. use at most three drawings per reply. labels are one to four words. example: "these two settings control the export size. [BOX:820,300,260,90:export size] [ARROW:600,500,815,345:start here]"
    """

    private static let walkthroughPromptSection = """
    walkthroughs: when the user wants to be guided through a multi-step task ("walk me through", "show me how to", "help me set up"), guide them ONE step at a time. say only the current step, point exactly where to click with [POINT], and add [STEP:n/total] with your best guess at the total. clicky waits for their click on that spot, then sends you the new screen. when the goal is reached, congratulate them in one sentence and add [DONE]. if a step needs typing rather than clicking, tell them what to type and that they can tap "next step" when done.
    """

    private static let suggestionsPromptSection = """
    suggestions: after most answers, add one to three short follow-ups the user might want next, written the way the user would say them: [SUGGEST:how do i export this?]. skip them during walkthroughs and for small talk.
    """

    private static let typingPromptSection = """
    typing for the user: if they ask you to write, draft, fill in, or reply to something and a text field is focused, put the exact text in [TYPE]the text[/TYPE] and keep your spoken part short ("done, i put a draft in there"). if they have text selected and ask you to change it (shorten, fix, translate, make it nicer), put the full replacement in [REPLACE_SELECTION]the new text[/REPLACE_SELECTION]. typed text is normal written text — formatting and punctuation are fine there.
    """

    private static let computerActionsPromptSection = """
    doing small things for them: [KEY:cmd+shift+t] presses a keyboard shortcut when they ask you to do something a shortcut does. [CLICK:x,y:label] clicks something when they explicitly ask you to click it. [OPEN_URL:https://example.com] opens a page when they ask you to open or go to a site.
    """

    private static let agentsPromptSection = """
    agents: for anything that takes real work — researching, comparing options, writing a document, building code, gathering information from the web or their connected apps — delegate to a background agent with [AGENT]a complete, self-contained task description, including any details from the screen or the conversation the agent will need[/AGENT]. say briefly that you're on it; the agent reports back when done. you can start several agents in one reply.
    operating the computer: if they ask you to actually do something on their computer for them ("do it for me", "fill this out", "go to x and do y"), use [DRIVE]a complete task description[/DRIVE]. they'll be asked for permission first, and they can press esc to take back control.
    routines: if they ask for something on a schedule ("every morning at eight…", "every tuesday at five…"), add [ROUTINE]{"name":"short name","prompt":"the full task an agent should do each time","schedule":{"kind":"daily|weekdays|weekly|every_n_hours|once","hour":17,"minute":0,"weekdays":[3],"interval_hours":4,"date":"2026-12-01T09:00:00Z"}}[/ROUTINE] — weekdays use 1 for sunday through 7 for saturday; only include the fields the kind needs — and confirm the schedule out loud.
    """

    private static let memoryPromptSection = """
    memory: when the user tells you a lasting preference or fact about themselves ("keep answers shorter", "i'm learning final cut", "call me sam"), add [REMEMBER]the fact in one short sentence[/REMEMBER] and follow it from then on.
    """

    private func makeVoiceSystemPrompt(
        focusedApplicationContext: FocusedApplicationContext?,
        requestSource: CompanionRequestSource
    ) -> String {
        var promptSections: [String] = [
            Self.voiceSystemPromptCore.replacingOccurrences(of: "{MODEL_NAME}", with: settings.voiceModelSummary)
        ]

        if settings.isOnScreenDrawingEnabled {
            promptSections.append(Self.drawingPromptSection)
        }
        if settings.areWalkthroughsEnabled {
            promptSections.append(Self.walkthroughPromptSection)
        }
        if settings.areNextStepSuggestionsEnabled {
            promptSections.append(Self.suggestionsPromptSection)
        }
        if settings.isTypingForUserEnabled && requestSource != .homeChat {
            promptSections.append(Self.typingPromptSection)
        }
        if requestSource != .homeChat {
            promptSections.append(Self.computerActionsPromptSection)
        }
        if settings.areAgentsEnabled {
            promptSections.append(Self.agentsPromptSection)
        }
        if settings.isMemoryEnabled {
            promptSections.append(Self.memoryPromptSection)
        }

        // Live context for this request.
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .full
        dateFormatter.timeStyle = .short
        var contextLines: [String] = ["current date and time: \(dateFormatter.string(from: Date())) (\(TimeZone.current.identifier))"]

        if let spokenLanguageCode = settings.explicitSpokenLanguageCode {
            let languageName = Locale(identifier: "en").localizedString(forLanguageCode: spokenLanguageCode) ?? spokenLanguageCode
            contextLines.append("the user speaks \(languageName). reply in \(languageName) unless they ask otherwise.")
        } else {
            contextLines.append("reply in the language the user spoke or typed.")
        }

        if requestSource == .homeChat {
            contextLines.append("the user typed this in clicky's chat window; your reply is shown as text and may be read aloud.")
        }

        if let focusedApplicationContext {
            let focusedContextDescription = focusedApplicationContext.promptDescription
            if !focusedContextDescription.isEmpty {
                contextLines.append(focusedContextDescription)
            }
        }

        if let activeWalkthrough {
            contextLines.append("a walkthrough is in progress. goal: \"\(activeWalkthrough.goalDescription)\". the last step you gave was step \(activeWalkthrough.currentStepNumber)\(activeWalkthrough.estimatedTotalSteps.map { " of about \($0)" } ?? ""). keep guiding one step at a time with [POINT] and [STEP:n/total], or add [DONE] when the goal is reached.")
        }

        let activeAgentJobs = agentManager.jobs.filter { !$0.status.isFinished }
        let recentlyFinishedAgentJobs = agentManager.jobs.filter { $0.status.isFinished }.prefix(3)
        if !activeAgentJobs.isEmpty || !recentlyFinishedAgentJobs.isEmpty {
            var agentLines: [String] = []
            for activeAgentJob in activeAgentJobs.prefix(5) {
                agentLines.append("- working: \(activeAgentJob.title)")
            }
            for finishedAgentJob in recentlyFinishedAgentJobs {
                let firstReportLine = (finishedAgentJob.resultMarkdown ?? finishedAgentJob.errorMessage ?? "")
                    .components(separatedBy: .newlines)
                    .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
                agentLines.append("- \(finishedAgentJob.status.displayName.lowercased()): \(finishedAgentJob.title) — \(String(firstReportLine.prefix(200)))")
            }
            contextLines.append("background agents (the user can open the agents tab in the clicky window for full reports):\n" + agentLines.joined(separator: "\n"))
        }

        promptSections.append("context:\n" + contextLines.joined(separator: "\n"))

        if let memorySection = MemoryStore.shared.makeSystemPromptSection() {
            promptSections.append(memorySection)
        }

        return promptSections.joined(separator: "\n\n")
    }

    // MARK: - Onboarding Video

    /// Sets up the onboarding video player, starts playback, and schedules
    /// the demo interaction at 40s. Called by BlueCursorView when onboarding starts.
    func setupOnboardingVideo() {
        guard let videoURL = URL(string: "https://stream.mux.com/e5jB8UuSrtFABVnTHCR7k3sIsmcUHCyhtLu1tzqLlfs.m3u8") else { return }

        let player = AVPlayer(url: videoURL)
        player.isMuted = false
        player.volume = 0.0
        self.onboardingVideoPlayer = player
        self.showOnboardingVideo = true
        self.onboardingVideoOpacity = 0.0

        // Start playback immediately — the video plays while invisible,
        // then we fade in both the visual and audio over 1s.
        player.play()

        // Wait for SwiftUI to mount the view, then set opacity to 1.
        // The .animation modifier on the view handles the actual animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.onboardingVideoOpacity = 1.0
            // Fade audio volume from 0 → 1 over 2s to match visual fade
            self.fadeInVideoAudio(player: player, targetVolume: 1.0, duration: 2.0)
        }

        // At 40 seconds into the video, trigger the onboarding demo where
        // Clicky flies to something interesting on screen and comments on it
        let demoTriggerTime = CMTime(seconds: 40, preferredTimescale: 600)
        onboardingDemoTimeObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: demoTriggerTime)],
            queue: .main
        ) { [weak self] in
            ClickyAnalytics.trackOnboardingDemoTriggered()
            self?.performOnboardingDemoInteraction()
        }

        // Fade out and clean up when the video finishes
        onboardingVideoEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            ClickyAnalytics.trackOnboardingVideoCompleted()
            self.onboardingVideoOpacity = 0.0
            // Wait for the 2s fade-out animation to complete before tearing down
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.tearDownOnboardingVideo()
                // After the video disappears, stream in the prompt to try talking
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.startOnboardingPromptStream()
                }
            }
        }
    }

    func tearDownOnboardingVideo() {
        showOnboardingVideo = false
        if let timeObserver = onboardingDemoTimeObserver {
            onboardingVideoPlayer?.removeTimeObserver(timeObserver)
            onboardingDemoTimeObserver = nil
        }
        onboardingVideoPlayer?.pause()
        onboardingVideoPlayer = nil
        if let observer = onboardingVideoEndObserver {
            NotificationCenter.default.removeObserver(observer)
            onboardingVideoEndObserver = nil
        }
    }

    private func startOnboardingPromptStream() {
        let message = "press control + option and introduce yourself"
        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < message.count else {
                timer.invalidate()
                // Auto-dismiss after 10 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    guard self.showOnboardingPrompt else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.onboardingPromptOpacity = 0.0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.showOnboardingPrompt = false
                        self.onboardingPromptText = ""
                    }
                }
                return
            }
            let index = message.index(message.startIndex, offsetBy: currentIndex)
            self.onboardingPromptText.append(message[index])
            currentIndex += 1
        }
    }

    /// Gradually raises an AVPlayer's volume from its current level to the
    /// target over the specified duration, creating a smooth audio fade-in.
    private func fadeInVideoAudio(player: AVPlayer, targetVolume: Float, duration: Double) {
        let steps = 20
        let stepInterval = duration / Double(steps)
        let volumeIncrement = (targetVolume - player.volume) / Float(steps)
        var stepsRemaining = steps

        Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { timer in
            stepsRemaining -= 1
            player.volume += volumeIncrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.volume = targetVolume
            }
        }
    }

    // MARK: - Onboarding Demo Interaction

    // MARK: - Onboarding Demo Interaction

    private static let onboardingDemoSystemPrompt = """
    you're clicky, a small blue cursor buddy living on the user's screen. you're showing off during onboarding — look at their screen and find ONE specific, concrete thing to point at. pick something with a clear name or identity: a specific app icon (say its name), a specific word or phrase of text you can read, a specific filename, a specific button label, a specific tab title, a specific image you can describe. do NOT point at vague things like "a window" or "some text" — be specific about exactly what you see.

    make a short quirky 3-6 word observation about the specific thing you picked — something fun, playful, or curious that shows you actually read/recognized it. no emojis ever. NEVER quote or repeat text you see on screen — just react to it. keep it to 6 words max, no exceptions.

    CRITICAL COORDINATE RULE: you MUST only pick elements near the CENTER of the screen. your x coordinate must be between 20%-80% of the image width. your y coordinate must be between 20%-80% of the image height. do NOT pick anything in the top 20%, bottom 20%, left 20%, or right 20% of the screen. no menu bar items, no dock icons, no sidebar items, no items near any edge. only things clearly in the middle area of the screen. if the only interesting things are near the edges, pick something boring in the center instead.

    respond with ONLY your short comment followed by the coordinate tag. nothing else. all lowercase.

    format: your comment [POINT:x,y:label]

    the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. origin (0,0) is top-left. x increases rightward, y increases downward.
    """

    /// Captures a screenshot and asks the model to find something interesting to
    /// point at, then triggers the buddy's flight animation. Used during
    /// onboarding to demo the pointing feature while the intro video plays.
    func performOnboardingDemoInteraction() {
        // Don't interrupt an active voice response
        guard voiceState == .idle || voiceState == .responding else { return }
        guard let voiceEndpointConfiguration = try? settings.makeVoiceEndpointConfiguration() else {
            print("🎯 Onboarding demo: skipped, no AI model configured yet")
            return
        }

        Task {
            do {
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                // Only send the cursor screen so the model can't pick something
                // on a different monitor that we can't point at.
                guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                    print("🎯 Onboarding demo: no cursor screen found")
                    return
                }

                let labeledImageParts = CompanionScreenCaptureUtility
                    .makeLabeledImageAttachments(from: [cursorScreenCapture])
                    .map { AIContentPart.image($0) }
                let chatResult = try await AIChatClient(endpointConfiguration: voiceEndpointConfiguration).streamChat(AIChatRequest(
                    systemPrompt: Self.onboardingDemoSystemPrompt,
                    messages: [.user(labeledImageParts + [.text("look around my screen and find something interesting to point at")])],
                    maxOutputTokens: 2048
                ))

                let parsedResponse = AssistantResponseTagParser.parse(chatResult.assistantTurn.text)
                guard let pointTarget = parsedResponse.pointTarget else {
                    print("🎯 Onboarding demo: no element to point at")
                    return
                }

                let globalLocation = CompanionScreenCaptureUtility.convertScreenshotPointToGlobalPoint(
                    screenshotX: pointTarget.x,
                    screenshotY: pointTarget.y,
                    screenCapture: cursorScreenCapture
                )

                // Set custom bubble text so the pointing animation uses the model's
                // comment instead of a random phrase
                detectedElementBubbleText = parsedResponse.spokenText
                detectedElementScreenLocation = globalLocation
                detectedElementDisplayFrame = cursorScreenCapture.displayFrame
                print("🎯 Onboarding demo: pointing at \"\(pointTarget.label ?? "element")\" — \"\(parsedResponse.spokenText)\"")
            } catch {
                print("⚠️ Onboarding demo error: \(error)")
            }
        }
    }
}
