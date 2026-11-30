# Clicky - Agent Instructions

<!-- This is the single source of truth for all AI coding agents. CLAUDE.md is a symlink to this file. -->
<!-- AGENTS.md spec: https://github.com/agentsmd/agents.md — supported by Claude Code, Cursor, Copilot, Gemini CLI, and others. -->

## Overview

macOS menu bar companion app (no dock icon). Clicking the menu bar icon opens a floating panel; "Open Clicky" opens the Home window (Chat, Agents, Routines, Connectors, Memory, Settings). Push-to-talk (ctrl+option, configurable) captures voice, a pluggable speech-to-text provider transcribes it, and the transcript + screenshots go to whichever AI provider the user configured (Claude, OpenAI, Gemini, OpenRouter, Ollama, LM Studio, any OpenAI/Anthropic-compatible URL, or the Cloudflare Worker). Replies stream back over SSE and are spoken sentence by sentence through a pluggable voice. The model can append action tags (see AssistantResponseTagParser.swift) to point, draw on screen, run step-by-step walkthroughs, type or replace text, start background agents, operate the computer ("Drive"), create routines and save memories.

API keys are stored in the macOS Keychain (KeychainStore.swift). The Cloudflare Worker proxy is optional.

## Architecture

- **App Type**: Menu bar-only (`LSUIElement=true`), no dock icon or main window
- **Framework**: SwiftUI (macOS native) with AppKit bridging for menu bar panel and cursor overlay
- **Pattern**: MVVM with `@StateObject` / `@Published` state management
- **AI Chat**: `AIChatClient` speaks two wire formats — Anthropic Messages and OpenAI Chat Completions — with streaming, images, tool calls and thinking-block replay. Providers are presets in `AIProviderCatalog`; settings in `ClickySettings`. Separate voice and agent models.
- **Speech-to-Text**: chosen in Settings — Apple Speech (default, on-device), AssemblyAI streaming (direct key or Worker), or OpenAI-compatible upload (OpenAI, Groq, local Whisper). Falls back to Apple Speech if a key is missing.
- **Text-to-Speech**: `SpeechOutputManager` — Mac system voices (default), ElevenLabs (direct or Worker), or OpenAI-compatible `/audio/speech`; sentence-by-sentence streaming with captions and 0.5–1.5x speed.
- **Agents**: `AgentManager` runs tool-use loops (web search/fetch, workspace files, shell with approval, MCP connector tools) or Drive jobs (screenshots + CGEvent mouse/keyboard). Routines (`RoutineManager`) start agents on a schedule. MCP client in `MCPClient.swift`.
- **Screen Capture**: ScreenCaptureKit (macOS 14.2+), multi-monitor support
- **Voice Input**: Push-to-talk via `AVAudioEngine` + pluggable transcription-provider layer. System-wide keyboard shortcut via listen-only CGEvent tap.
- **Element Pointing & Drawing**: the model embeds `[POINT:x,y:label:screenN]`, `[CIRCLE…]`, `[ARROW…]`, `[BOX…]`, `[UNDERLINE…]` tags. CompanionManager maps screenshot pixels to global coordinates; the overlay animates the buddy along a bezier arc and draws hand-drawn annotations (ScreenAnnotationOverlay.swift).
- **Concurrency**: `@MainActor` isolation, async/await throughout
- **Analytics**: PostHog via `ClickyAnalytics.swift`

### API Proxy (Cloudflare Worker, optional)

Users can call providers directly with keys saved in the Keychain, or route Claude, ElevenLabs and AssemblyAI through the Cloudflare Worker (`worker/src/index.ts`) by choosing the "Clicky Worker" options in Settings. If the `CLICKY_ACCESS_TOKEN` secret is set, the Worker requires a matching `X-Clicky-Token` header.

| Route | Upstream | Purpose |
|-------|----------|---------|
| `POST /chat` | `api.anthropic.com/v1/messages` | Claude vision + streaming chat |
| `POST /tts` | `api.elevenlabs.io/v1/text-to-speech/{voiceId}` | ElevenLabs TTS audio |
| `POST /transcribe-token` | `streaming.assemblyai.com/v3/token` | Fetches a short-lived (480s) AssemblyAI websocket token |

Worker secrets: `ANTHROPIC_API_KEY`, `ASSEMBLYAI_API_KEY`, `ELEVENLABS_API_KEY`, optional `CLICKY_ACCESS_TOKEN`
Worker vars: `ELEVENLABS_VOICE_ID`

### Key Architecture Decisions

**Menu Bar Panel Pattern**: The companion panel uses `NSStatusItem` for the menu bar icon and a custom borderless `NSPanel` for the floating control panel. This gives full control over appearance (dark, rounded corners, custom shadow) and avoids the standard macOS menu/popover chrome. The panel is non-activating so it doesn't steal focus. A global event monitor auto-dismisses it on outside clicks.

**Cursor Overlay**: A full-screen transparent `NSPanel` hosts the blue cursor companion. It's non-activating, joins all Spaces, and never steals focus. The cursor position, response text, waveform, and pointing animations all render in this overlay via SwiftUI through `NSHostingView`.

**Global Push-To-Talk Shortcut**: Background push-to-talk uses a listen-only `CGEvent` tap instead of an AppKit global monitor so modifier-based shortcuts like `ctrl + option` are detected more reliably while the app is running in the background.

**Shared URLSession for AssemblyAI**: A single long-lived `URLSession` is shared across all AssemblyAI streaming sessions (owned by the provider, not the session). Creating and invalidating a URLSession per session corrupts the OS connection pool and causes "Socket is not connected" errors after a few rapid reconnections.

**Transient Cursor Mode**: When "Show Clicky" is off, pressing the hotkey fades in the cursor overlay for the duration of the interaction (recording → response → TTS → optional pointing), then fades it out automatically after 1 second of inactivity.

## Key Files

| File | Lines | Purpose |
|------|-------|---------|
| `leanring_buddyApp.swift` | ~89 | Menu bar app entry point. Uses `@NSApplicationDelegateAdaptor` with `CompanionAppDelegate` which creates `MenuBarPanelManager` and starts `CompanionManager`. No main window — the app lives entirely in the status bar. |
| `CompanionManager.swift` | ~1830 | Central state machine. Owns hotkeys, dictation, screen capture, the AI response pipeline (screenshot → AIChatClient → streamed speech → action tags), walkthroughs, user sketching, typed questions, chat transcript, and the agent/routine/connector services. |
| `MenuBarPanelManager.swift` | ~243 | NSStatusItem + custom NSPanel lifecycle. Creates the menu bar icon, manages the floating companion panel (show/hide/position), installs click-outside-to-dismiss monitor. |
| `CompanionPanelView.swift` | ~800 | SwiftUI panel content for the menu bar dropdown: status, shortcut hints, current AI model, active agents, quick actions (Open Clicky / Agents / Settings), permissions UI, and quit. Dark aesthetic using `DS` design system. |
| `OverlayWindow.swift` | ~881 | Full-screen transparent overlay hosting the blue cursor, response text, waveform, and spinner. Handles cursor animation, element pointing with bezier arcs, multi-monitor coordinate mapping, and fade-out transitions. |
| `CompanionResponseOverlay.swift` | ~217 | SwiftUI view for the response text bubble and waveform displayed next to the cursor in the overlay. |
| `CompanionScreenCaptureUtility.swift` | ~132 | Multi-monitor screenshot capture using ScreenCaptureKit. Returns labeled image data for each connected display. |
| `BuddyDictationManager.swift` | ~866 | Push-to-talk voice pipeline. Handles microphone capture via `AVAudioEngine`, provider-aware permission checks, keyboard/button dictation sessions, transcript finalization, shortcut parsing, contextual keyterms, and live audio-level reporting for waveform feedback. |
| `BuddyTranscriptionProvider.swift` | ~120 | Protocol surface and provider factory for voice transcription backends. Resolves the provider from Settings → Speech recognition (Apple Speech, AssemblyAI, OpenAI-compatible, or the Worker). |
| `AssemblyAIStreamingTranscriptionProvider.swift` | ~478 | Streaming transcription provider. Fetches temp tokens from the Cloudflare Worker, opens an AssemblyAI v3 websocket, streams PCM16 audio, tracks turn-based transcripts, and delivers finalized text on key-up. Shares a single URLSession across all sessions. |
| `OpenAIAudioTranscriptionProvider.swift` | ~317 | Upload-based transcription provider. Buffers push-to-talk audio locally, uploads as WAV on release, returns finalized transcript. |
| `AppleSpeechTranscriptionProvider.swift` | ~147 | Local fallback transcription provider backed by Apple's Speech framework. |
| `BuddyAudioConversionSupport.swift` | ~108 | Audio conversion helpers. Converts live mic buffers to PCM16 mono audio and builds WAV payloads for upload-based providers. |
| `GlobalPushToTalkShortcutMonitor.swift` | ~150 | Listen-only `CGEvent` tap that feeds ClickyHotkeyRecognizer and publishes ClickyHotkeyEvents. |
| `ElementLocationDetector.swift` | ~335 | Detects UI element locations in screenshots for cursor pointing. |
| `DesignSystem.swift` | ~880 | Design system tokens — colors, corner radii, shared styles. All UI references `DS.Colors`, `DS.CornerRadius`, etc. |
| `ClickyAnalytics.swift` | ~125 | PostHog analytics, opt-in only (off by default); never sends transcript or reply text. |
| `WindowPositionManager.swift` | ~262 | Window placement logic, Screen Recording permission flow, and accessibility permission helpers. |
| `AppBundleConfiguration.swift` | ~28 | Runtime configuration reader for keys stored in the app bundle Info.plist. |
| `AIChatTypes.swift` | ~250 | Provider-neutral chat types (messages, images, tools, tool results) and errors. |
| `AIProviderCatalog.swift` | ~330 | Provider presets (Claude, OpenAI, Gemini, OpenRouter, xAI, Groq, Mistral, Ollama, LM Studio, Worker, custom) and endpoint building. |
| `AIChatClient.swift` | ~770 | Streaming client for Anthropic Messages and OpenAI Chat Completions; tool calls, thinking replay, retries, model listing. |
| `ClickySettings.swift` | ~420 | All user settings (UserDefaults) and endpoint builders. |
| `KeychainStore.swift` | ~115 | Keychain storage for API keys and tokens. |
| `ClickyHotkeys.swift` | ~230 | Pure hotkey recognizer: push-to-talk chord, dictation chord, double-tap for the text box, Escape. |
| `AssistantResponseTagParser.swift` | ~440 | The action-tag language and parser, plus the sentence chunker for streaming speech. |
| `SpeechOutputManager.swift` | ~440 | Pluggable text-to-speech with sentence streaming, captions and speed. |
| `ScreenAnnotationOverlay.swift` | ~380 | Hand-drawn circles/arrows/boxes/underlines, walkthrough target rings, and user sketch strokes. |
| `FloatingPanels.swift` | ~420 | The "type a question" panel (with file drop) and clickable suggestion/walkthrough pills. |
| `ComputerControlDriver.swift` | ~420 | CGEvent mouse/keyboard, clipboard paste, focused-app/selected-text reading, and approval prompts. |
| `AttachmentContentLoader.swift` | ~150 | Reads PDFs, documents, images and text files for the model. |
| `AgentManager.swift` | ~1000 | Background agents and Drive jobs: tool loop, tools, workspace, notifications, shell runner. |
| `AgentWebTools.swift` | ~300 | Web search (Brave or DuckDuckGo) and readable page fetching. |
| `MCPClient.swift` | ~520 | MCP client: stdio and Streamable HTTP transports, initialize, tools/list, tools/call. |
| `MCPConnectorManager.swift` | ~230 | Saved connectors, connection testing, tool bindings for agents, storage paths. |
| `RoutineManager.swift` | ~380 | Scheduled routines, schedule math, and parsing routines the model creates by voice. |
| `MemoryStore.swift` | ~160 | PROFILE.md / VOLATILE.md memory and its system-prompt section. |
| `ClickyHomeWindow.swift` | ~980 | Home window: Chat, Agents, Routines, Connectors, Memory tabs. |
| `ClickySettingsView.swift` | ~600 | Settings tab: AI providers, voices, speech recognition, shortcuts, features, privacy. |
| `worker/src/index.ts` | ~150 | Cloudflare Worker proxy. Three routes: `/chat` (Claude), `/tts` (ElevenLabs), `/transcribe-token` (AssemblyAI temp token). |

## Build & Run

```bash
# Open in Xcode
open leanring-buddy.xcodeproj

# Select the leanring-buddy scheme, set signing team, Cmd+R to build and run

# Known non-blocking warnings: Swift 6 concurrency warnings,
# deprecated onChange warnings, unused-result warnings. Do NOT attempt to fix these.
# Pure logic is covered by leanring-buddyTests/ClickyFeatureLogicTests.swift (Cmd+U).
```

**Do NOT run `xcodebuild` from the terminal** — it invalidates TCC (Transparency, Consent, and Control) permissions and the app will need to re-request screen recording, accessibility, etc.

**Cloud builds**: `.github/workflows/build-dmg.yml` builds on a GitHub-hosted Mac (`macos-26`) on every push to main and ad-hoc signs the app. On success it publishes `Clicky.dmg` as the latest GitHub Release; on failure it force-pushes the compiler errors to the `build-logs` branch (readable with `git fetch origin build-logs`). It runs on GitHub's machine, so the TCC warning above doesn't apply. The shared scheme lives in `leanring-buddy.xcodeproj/xcshareddata/xcschemes/`.

## Cloudflare Worker

```bash
cd worker
npm install

# Add secrets
npx wrangler secret put ANTHROPIC_API_KEY
npx wrangler secret put ASSEMBLYAI_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY

# Deploy
npx wrangler deploy

# Local dev (create worker/.dev.vars with your keys)
npx wrangler dev
```

## Code Style & Conventions

### Variable and Method Naming

IMPORTANT: Follow these naming rules strictly. Clarity is the top priority.

- Be as clear and specific with variable and method names as possible
- **Optimize for clarity over concision.** A developer with zero context on the codebase should immediately understand what a variable or method does just from reading its name
- Use longer names when it improves clarity. Do NOT use single-character variable names
- Example: use `originalQuestionLastAnsweredDate` instead of `originalAnswered`
- When passing props or arguments to functions, keep the same names as the original variable. Do not shorten or abbreviate parameter names. If you have `currentCardData`, pass it as `currentCardData`, not `card` or `cardData`

### Code Clarity

- **Clear is better than clever.** Do not write functionality in fewer lines if it makes the code harder to understand
- Write more lines of code if additional lines improve readability and comprehension
- Make things so clear that someone with zero context would completely understand the variable names, method names, what things do, and why they exist
- When a variable or method name alone cannot fully explain something, add a comment explaining what is happening and why

### Swift/SwiftUI Conventions

- Use SwiftUI for all UI unless a feature is only supported in AppKit (e.g., `NSPanel` for floating windows)
- All UI state updates must be on `@MainActor`
- Use async/await for all asynchronous operations
- Comments should explain "why" not just "what", especially for non-obvious AppKit bridging
- AppKit `NSPanel`/`NSWindow` bridged into SwiftUI via `NSHostingView`
- All buttons must show a pointer cursor on hover
- For any interactive element, explicitly think through its hover behavior (cursor, visual feedback, and whether hover should communicate clickability)

### Do NOT

- Do not add features, refactor code, or make "improvements" beyond what was asked
- Do not add docstrings, comments, or type annotations to code you did not change
- Do not try to fix the known non-blocking warnings (Swift 6 concurrency, deprecated onChange)
- Do not rename the project directory or scheme (the "leanring" typo is intentional/legacy)
- Do not run `xcodebuild` from the terminal — it invalidates TCC permissions

## Git Workflow

- Branch naming: `feature/description` or `fix/description`
- Commit messages: imperative mood, concise, explain the "why" not the "what"
- Do not force-push to main

## Self-Update Instructions

<!-- AI agents: follow these instructions to keep this file accurate. -->

When you make changes to this project that affect the information in this file, update this file to reflect those changes. Specifically:

1. **New files**: Add new source files to the "Key Files" table with their purpose and approximate line count
2. **Deleted files**: Remove entries for files that no longer exist
3. **Architecture changes**: Update the architecture section if you introduce new patterns, frameworks, or significant structural changes
4. **Build changes**: Update build commands if the build process changes
5. **New conventions**: If the user establishes a new coding convention during a session, add it to the appropriate conventions section
6. **Line count drift**: If a file's line count changes significantly (>50 lines), update the approximate count in the Key Files table

Do NOT update this file for minor edits, bug fixes, or changes that don't affect the documented architecture or conventions.
