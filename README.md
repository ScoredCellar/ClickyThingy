# Clicky (bring-your-own-AI edition)

This branch upgrades the open-source Clicky toward feature parity with HeyClicky, and lets it run on **any AI** — Claude, OpenAI, Google Gemini, OpenRouter, xAI, Groq, Mistral, a local model in Ollama or LM Studio, or any OpenAI- or Anthropic-compatible URL. No Cloudflare Worker is required anymore: paste a key in Settings and go. (The Worker still works if you prefer keeping keys off your Mac.)

## What it can do

| Feature | How to use it |
|---|---|
| Talk about your screen | Hold **ctrl + option**, speak, release. Replies are spoken sentence by sentence as they're written, with captions. |
| Type instead | **Double-tap control** anywhere, or use the Chat tab in the Clicky window. Drop PDFs, documents or images on the box to ask about them. |
| Pointing | The blue buddy flies to the button or menu it's talking about. |
| Drawing on screen | Clicky circles, arrows, boxes and underlines things in a hand-drawn style. |
| Point things out yourself | While holding the talk keys, drag the mouse to circle or underline something; the marks are added to the screenshot. |
| Walkthroughs | "Walk me through exporting this video" — one step at a time; it advances when you click the ring (up to 15 steps). |
| Next-step suggestions | Clickable follow-up pills after answers. |
| Edit text in place | Select text anywhere and say "make this shorter" / "translate this"; or "reply to this email" to have it typed for you. |
| Dictation | Hold **fn + control** to dictate into any app, with AI cleanup and a custom dictionary. |
| Agents | Say "agent, compare the three best budget mechanical keyboards" (or let Clicky delegate). Agents search the web, read pages, write files, run commands (with permission), use your connectors, and report back with a notification. |
| Drive (computer control) | "Fill this form out for me" — with your permission, Clicky operates the mouse and keyboard. Move the mouse or press **esc** to take over. |
| Routines | "Every weekday at 8:30, summarize the top AI news" — scheduled agent runs. Pause after 3 failures. |
| Connectors | Add MCP servers (local command or URL + token) so agents can use your apps. |
| Memory | Remembers stated preferences (PROFILE.md) and recent activity (VOLATILE.md) as editable text. Screenshots are never stored. |
| Voices | Free built-in Mac voices, ElevenLabs, or OpenAI-compatible speech; speed 0.5x–1.5x. |
| Speech recognition | Apple Speech (free, on-device), AssemblyAI streaming, or OpenAI-compatible (OpenAI, Groq Whisper, local Whisper). Language picker. |

Not included (they can't come from a repo): Windows (the Mac app is native Swift), HeyClicky accounts/billing, their Chrome extension, and 3D models.

## Setup (about 5 minutes)

1. Install Xcode from the Mac App Store (version 26 or newer). In Xcode → Settings → Accounts, add your Apple ID (a free one works).
2. Open `leanring-buddy.xcodeproj`, click the blue **leanring-buddy** project at the top of the left sidebar → **leanring-buddy** target → **Signing & Capabilities**, and pick your "(Personal Team)" in the Team menu. Wait for the packages to finish downloading, then press **Cmd + R**.
3. To keep it installed: Product → Show Build Folder in Finder → Products → Debug, and drag **Clicky** into Applications. Quit the copy Xcode started and open the one in Applications. It adds itself to your login items.
4. Click the menu bar icon, grant Microphone, Accessibility, Screen Recording and Screen Content, then press **Start**.
5. In the Clicky window → **Settings → AI model**, pick a provider, paste your API key, press **Fetch models** / **Test connection**. For agents, a stronger model (e.g. Claude Opus) works best.
6. Optional: pick a voice and speech recognition provider (the free Mac options work out of the box), add a Brave Search key for agents, and add connectors.

Using a local model: install Ollama, `ollama pull` a vision-capable model, choose **Ollama (local, free)**, press **Fetch models**, and pick it.

Using the Cloudflare Worker instead of local keys: deploy `worker/` as described below, optionally `npx wrangler secret put CLICKY_ACCESS_TOKEN`, then set the Worker URL and token under **Settings → Clicky Worker** and choose "Clicky Worker" as the provider.

Privacy: analytics are now **off by default** (opt in under Settings → Privacy) and never include what you say. Keys live in the Keychain; memory, routines and agent files stay in `~/Library/Application Support/Clicky` and `~/Documents/Clicky Agents`.

---

## Get HeyClicky for Mac and Windows

The official app is **[HeyClicky](https://www.heyclicky.com/)**, an AI buddy for Mac and Windows, made by me and the team.

- **Mac:** [download HeyClicky for Mac](https://www.heyclicky.com/for-mac) (macOS 14.2 or later)
- **Windows:** [download HeyClicky for Windows](https://www.heyclicky.com/for-windows) (Windows 10 and 11)

Those are the only official downloads. Other Windows apps built from this repo are community ports, not made by us.

---

Update: April 27, 2026.

Hi there! I'm Farza, the guy that made Clicky.

The existing codebase remains open source. Tinker with it, make it yours, start a company out of it, do whatever you want I don't mind. But, for all the new stuff I'm hacking on, gonna keep it private. To get the latest version, HeyClicky for Mac or Windows, go to [heyclicky.com](https://www.heyclicky.com/).

I also tweeted about this [here](https://x.com/FarzaTV/status/2043402737828962489).

Go crazy with this repo!! It's an MIT license.

# Hi, this is Clicky.
It's an AI teacher that lives as a buddy next to your cursor. It can see your screen, talk to you, and even point at stuff. Kinda like having a real teacher next to you.

Download HeyClicky for free for [Mac](https://www.heyclicky.com/for-mac) or [Windows](https://www.heyclicky.com/for-windows).

Here's the [original tweet](https://x.com/FarzaTV/status/2041314633978659092) that kinda blew up for a demo for more context.

![Clicky — an ai buddy that lives on your mac](clicky-demo.gif)

This is the open-source version of Clicky for those that want to hack on it, build their own features, or just see how it works under the hood.

## Get started with Claude Code

The fastest way to get this running is with [Claude Code](https://docs.anthropic.com/en/docs/claude-code).

Once you get Claude running, paste this:

```
Hi Claude.

Clone https://github.com/farzaa/clicky.git into my current directory.

Then read the CLAUDE.md. I want to get Clicky running locally on my Mac.

Help me set up everything — the Cloudflare Worker with my own API keys, the proxy URLs, and getting it building in Xcode. Walk me through it.
```

That's it. It'll clone the repo, read the docs, and walk you through the whole setup. Once you're running you can just keep talking to it — build features, fix bugs, whatever. Go crazy.

## Manual setup

If you want to do it yourself, here's the deal.

### Prerequisites

- macOS 14.2+ (for ScreenCaptureKit)
- Xcode 15+
- Node.js 18+ (for the Cloudflare Worker)
- A [Cloudflare](https://cloudflare.com) account (free tier works)
- API keys for: [Anthropic](https://console.anthropic.com), [AssemblyAI](https://www.assemblyai.com), [ElevenLabs](https://elevenlabs.io)

### 1. Set up the Cloudflare Worker

The Worker is a tiny proxy that holds your API keys. The app talks to the Worker, the Worker talks to the APIs. This way your keys never ship in the app binary.

```bash
cd worker
npm install
```

Now add your secrets. Wrangler will prompt you to paste each one:

```bash
npx wrangler secret put ANTHROPIC_API_KEY
npx wrangler secret put ASSEMBLYAI_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY
```

For the ElevenLabs voice ID, open `wrangler.toml` and set it there (it's not sensitive):

```toml
[vars]
ELEVENLABS_VOICE_ID = "your-voice-id-here"
```

Deploy it:

```bash
npx wrangler deploy
```

It'll give you a URL like `https://your-worker-name.your-subdomain.workers.dev`. Copy that.

### 2. Run the Worker locally (for development)

If you want to test changes to the Worker without deploying:

```bash
cd worker
npx wrangler dev
```

This starts a local server (usually `http://localhost:8787`) that behaves exactly like the deployed Worker. You'll need to create a `.dev.vars` file in the `worker/` directory with your keys:

```
ANTHROPIC_API_KEY=sk-ant-...
ASSEMBLYAI_API_KEY=...
ELEVENLABS_API_KEY=...
ELEVENLABS_VOICE_ID=...
```

Then update the proxy URLs in the Swift code to point to `http://localhost:8787` instead of the deployed Worker URL while developing. Grep for `clicky-proxy` to find them all.

### 3. Update the proxy URLs in the app

The app has the Worker URL hardcoded in a few places. Search for `your-worker-name.your-subdomain.workers.dev` and replace it with your Worker URL:

```bash
grep -r "clicky-proxy" leanring-buddy/
```

You'll find it in:
- `CompanionManager.swift` — Claude chat + ElevenLabs TTS
- `AssemblyAIStreamingTranscriptionProvider.swift` — AssemblyAI token endpoint

### 4. Open in Xcode and run

```bash
open leanring-buddy.xcodeproj
```

In Xcode:
1. Select the `leanring-buddy` scheme (yes, the typo is intentional, long story)
2. Set your signing team under Signing & Capabilities
3. Hit **Cmd + R** to build and run

The app will appear in your menu bar (not the dock). Click the icon to open the panel, grant the permissions it asks for, and you're good.

### Permissions the app needs

- **Microphone** — for push-to-talk voice capture
- **Accessibility** — for the global keyboard shortcut (Control + Option)
- **Screen Recording** — for taking screenshots when you use the hotkey
- **Screen Content** — for ScreenCaptureKit access

## Architecture

If you want the full technical breakdown, read `CLAUDE.md`. But here's the short version:

**Menu bar app** (no dock icon) with two `NSPanel` windows — one for the control panel dropdown, one for the full-screen transparent cursor overlay. Push-to-talk streams audio over a websocket to AssemblyAI, sends the transcript + screenshot to Claude via streaming SSE, and plays the response through ElevenLabs TTS. Claude can embed `[POINT:x,y:label:screenN]` tags in its responses to make the cursor fly to specific UI elements across multiple monitors. All three APIs are proxied through a Cloudflare Worker.

## Project structure

```
leanring-buddy/          # Swift source (yes, the typo stays)
  CompanionManager.swift    # Central state machine
  CompanionPanelView.swift  # Menu bar panel UI
  ClaudeAPI.swift           # Claude streaming client
  ElevenLabsTTSClient.swift # Text-to-speech playback
  OverlayWindow.swift       # Blue cursor overlay
  AssemblyAI*.swift         # Real-time transcription
  BuddyDictation*.swift     # Push-to-talk pipeline
worker/                  # Cloudflare Worker proxy
  src/index.ts              # Three routes: /chat, /tts, /transcribe-token
CLAUDE.md                # Full architecture doc (agents read this)
```

## Contributing

PRs welcome. If you're using Claude Code, it already knows the codebase — just tell it what you want to build and point it at `CLAUDE.md`.

Got feedback? DM me on X [@farzatv](https://x.com/farzatv).
