# AskBar

A native macOS menu-bar AI assistant. Summon a floating bar from anywhere with **⌘⇧Space**, type or speak, and get streaming responses from Claude, ChatGPT, Groq, Gemini, OpenRouter, or NVIDIA. Includes a **Meeting Mode** that listens to call audio (Zoom, Google Meet, Teams, Webex, Safari, Chrome) and replies inline as the other speaker talks.

## Download

**[⬇︎ Download AskBar.dmg (latest)](https://github.com/aryankinha/AskBar/releases/latest/download/AskBar.dmg)**

All releases: <https://github.com/aryankinha/AskBar/releases>

> The DMG is **ad-hoc signed**, not notarized. macOS will block it on first launch with a Gatekeeper warning. To open it:
>
> 1. Drag **AskBar.app** to **Applications**.
> 2. Right-click **AskBar.app** → **Open** → **Open** in the dialog. *(Required only the first time.)*
>
> Or from a terminal: `xattr -dr com.apple.quarantine /Applications/AskBar.app`

## Features

- Lives in the menu bar — no Dock icon
- Global hotkey: **⌘⇧Space** from any app (uses Carbon API — no Accessibility permission needed)
- Voice session shortcut: **⌘⇧V** opens AskBar and starts dictation
- Floating, draggable bar (remembers position; auto-recovers if dragged off-screen)
- Type **or** speak (built-in speech recognition, auto-stop on silence, auto-send on stop)
- 6 providers: Claude, OpenAI, Groq, Gemini, OpenRouter, NVIDIA — with per-provider model picker
- Streaming token-by-token responses
- **Meeting Mode**: captures system audio from call apps via `ScreenCaptureKit`, transcribes it offline with a bundled `CrispASR` (`Qwen3-ASR-0.6B` Q4_K) + Silero VAD engine (zero extra downloads), and replies to each utterance inline in a unified chat thread. Optional auto-suggest on a timer.
- **Resume & role notes**: upload a PDF/TXT/MD/RTF resume in **Settings → Resume** (extracted text stays local under Application Support) and add optional target-role notes so replies stay grounded in your background.
- Hotkey-driven **Reply / Recap / Follow-up** modes while Meeting Mode is listening, with speaker-labelled, timestamped live transcript. Shortcuts are editable in Settings; defaults are ⌥Space, ⌥R, and ⌥F.
- One scrolling thread for you / AI / them / auto-suggestions (keeps recent Q&A turns as conversation memory for follow-ups)

## Requirements

- macOS 14.0+
- Xcode 26.3+ (the project uses synchronized folder groups)

## Build

Open `AskBar.xcodeproj` in Xcode and press ⌘R, or:

```bash
xcodebuild -project AskBar.xcodeproj -scheme AskBar -configuration Release build
```

## Test

```bash
xcodebuild -project AskBar.xcodeproj -scheme AskBar -destination 'platform=macOS' test
```

The unit suite covers provider catalogs, SSE/error parsing, Keychain storage and migration, transcript buffering, window geometry, and PCM audio conversion. ScreenCaptureKit, TCC prompts, and real microphone input are not exercised by automated tests.

## Package as DMG

```bash
./build_dmg.sh
```

Uses only macOS built-ins (`xcodebuild` + `hdiutil`). The DMG is written to `build/AskBar.dmg`.

## Keep permissions across rebuilds (recommended)

macOS ties Screen Recording, Microphone, and Speech grants to the app's code signature. Ad-hoc rebuilds create a new signature, so macOS can ask again. Create a one-time local signing identity:

```bash
sudo ./setup-signing.sh
./build_dmg.sh
```

The script creates an **AskBar Local Signing** certificate in your login keychain. `build_dmg.sh` detects it automatically and uses it for every build. This is adapted from Stealth's MIT-licensed signing setup.

## First-launch permissions

1. **Microphone** + **Speech Recognition** — prompted the first time you tap the mic. Approve both.
2. **Screen & System Audio Recording** — prompted the first time you enable Meeting Mode.
   - System Settings → Privacy & Security → **Screen & System Audio Recording** → enable AskBar.
   - macOS will ask you to relaunch AskBar after enabling.

> The hotkey uses the Carbon API and does **not** require Accessibility permission.
## Configure API keys

1. Click the **waveform** icon in the menu bar → **Settings…**
2. Open the **API Keys** tab.
3. Paste your key for any/all of:
   - Claude — https://console.anthropic.com/
   - OpenAI — https://platform.openai.com/api-keys
   - Groq — https://console.groq.com/keys
   - Gemini — https://aistudio.google.com/app/apikey
   - OpenRouter — https://openrouter.ai/keys
   - NVIDIA — https://build.nvidia.com/

Keys are stored in the **macOS Keychain**, not in the preferences file. Keys written by older AskBar builds are migrated automatically the first time they are read.

Each provider row has a **Test connection** button. It saves the key, sends one tiny request using the selected model, and reports whether the key/model work before you rely on them in a meeting.

## Privacy

- **API keys** live in the Keychain and are sent only to the provider you select.
- **Voice input** uses Apple's speech recognition. **Meeting Mode** runs 100% locally via the bundled `CrispASR` + `Qwen3-ASR-0.6B` + Silero VAD models — no meeting audio is sent to a speech server.
- **Meeting Mode** captures call audio through ScreenCaptureKit. If none of the supported call apps is running, it falls back to all system audio on the display; the UI shows a warning when that happens. AskBar excludes its own windows and audio from capture.
- **Prompts and meeting context** are sent to the selected AI provider (Claude, OpenAI, Groq, Gemini, OpenRouter, or NVIDIA).

## Known limitations

- Meeting Mode transcribes the other side of the call; your microphone is used for dictation, not as a continuous "You" meeting track yet.
- Meeting transcription language is English (India) by default. Hinglish uses Qwen3-ASR with an English prefill and Roman-script context prompt; Hindi/Hinglish replies are given in Roman Hinglish.
- "Reply to each utterance" makes one paid API request per speaker pause. Turn it off in the Meeting Mode popover if you only want timer-based suggestions.
- No launch-at-login, auto-update, or notarized distribution yet. The DMG is ad-hoc signed and Gatekeeper will warn on first launch.

## Usage

- **⌘⇧Space** — toggle the bar
- **⌘⇧V** — open the bar and immediately start dictation (can be disabled in Settings)
- **⌥Space / ⌥R / ⌥F** — while Meeting Mode is listening: Reply / Recap / Follow-up. Change these in Settings → General → Meeting suggestions.
- **Return** — send the query
- **Esc** — stop dictation and hide the bar
- **Mic button** — dictate (auto-stops on silence, auto-sends after stop)
- **Person-wave pill** — open Meeting Mode controls (listen, auto-respond per utterance, auto-suggest on a timer)
- Drag the bar to reposition; the position is remembered

## Releasing a new build

```bash
./build_dmg.sh
gh release create v1.0 --title "AskBar v1.0" --generate-notes build/AskBar.dmg
```

The `Download` link in this README always points at `releases/latest/download/AskBar.dmg`, so it auto-updates with each release.
