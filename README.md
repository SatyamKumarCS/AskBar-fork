# AskBar

A native macOS menu-bar AI assistant. Summon a floating bar from anywhere with **⌘⇧Space**, type or speak, and get streaming responses from Claude, ChatGPT, Groq, Gemini, OpenRouter, NVIDIA, or DeepSeek. Includes a **Meeting Mode** that listens to call audio (Zoom, Google Meet, Teams, Webex, Safari, Chrome) and replies inline as the other speaker talks, plus **Solve the screen** (**⌥⇧S**) for the question in front of you and **Projects** so "explain your project" answers come from your own code.

## Download

**[⬇︎ Download AskBar.dmg (latest)](https://github.com/aryankinha/AskBar/releases/latest/download/AskBar.dmg)**

All releases: <https://github.com/aryankinha/AskBar/releases>

> The DMG is **not notarized**, so macOS blocks it the first time. To open it:
>
> 1. Drag **AskBar.app** to **Applications** and open it. On the warning, click **Done** (not *Move to Bin*).
> 2. Open **System Settings → Privacy & Security**, scroll to *"AskBar was blocked to protect your Mac"* and click **Open Anyway** (enter your Mac password if asked).
> 3. Open AskBar again and click **Open**. *(Required only the first time.)*
>
> The DMG also contains a **How to open AskBar.txt** with these steps. Or from a terminal: `xattr -dr com.apple.quarantine /Applications/AskBar.app`

## Features

- Lives in the menu bar — no Dock icon
- Global hotkey: **⌘⇧Space** from any app (uses Carbon API — no Accessibility permission needed)
- Voice session shortcut: **⌘⇧V** opens AskBar and starts dictation
- Floating, draggable, resizable bar (remembers position, width and answer height; auto-recovers if dragged off-screen), with a **≡ drag handle** on the left
- **Minimise / restore**: the chevron in the conversation header shrinks the bar back to one line without losing the answer; an **Answer** pill brings it back (spinner while a reply is written, a dot when a new one arrived)
- **Double-tap ⌘** hides / shows the bar without losing the conversation (optional; needs Input Monitoring)
- Type **or** speak (built-in speech recognition, auto-stop on silence, auto-send on stop)
- 7 providers: Claude, OpenAI, Groq, Gemini, OpenRouter, NVIDIA, DeepSeek — with per-provider model picker. Groq's gpt-oss models and DeepSeek reason lightly for live replies (fast first word) and harder for solve-the-screen; rate-limited (429) requests are retried automatically after the wait the provider asks for.
- Streaming token-by-token responses, with inline markdown and code blocks that have a **Copy** button
- **Solve the screen**: the camera button or **⌥⇧S** captures the display in memory (AskBar's own windows excluded), reads it with on-device OCR, and answers the question on it — code with approach and complexity, MCQs, SQL, aptitude. The screenshot is attached only for models that accept images; other models get the OCR text. The shortcut is editable in Settings.
- **Projects**: add a GitHub repo (public, or private with a token) or a local folder in **Settings → Projects**, optionally let the AI write a one-time project brief, and questions about that project are answered from its real files (with a *Where:* pointer to the file, function and line). Questions that aren't about a project add nothing to the request.
- **Hidden from screen sharing**: every AskBar window — the bar, Settings, popovers, menus and tooltips — is excluded from screenshots, recordings and screen shares.
- **Meeting Mode**: captures system audio from call apps via `ScreenCaptureKit`, transcribes it offline with a bundled `CrispASR` (`Qwen3-ASR-0.6B` Q4_K) + Silero VAD engine (zero extra downloads), and replies to each utterance inline in a unified chat thread. If the speaker only paused mid-question, the next fragment is merged into the same bubble and the whole question is answered. Optional auto-suggest on a timer.
- **Alternative transcription engine** (Settings → Meeting → *Transcription accuracy*): **Groq → WhisperKit** sends each utterance found by the Silero VAD to Groq `whisper-large-v3` (free API key), then on-device WhisperKit `large-v3-turbo` (one-time ≈ 630 MB download), and falls back to the offline Qwen3-ASR result — so technical terms like SRAM / DRAM come out right. The offline engine stays the default.
- **Hinglish converter**: in Hinglish mode, any Devanagari in the meeting transcript is converted on-device to everyday Roman Hinglish ("अब रिलोकेट कर लोगे" → "ab riloket kar loge"); Hindi mode keeps Devanagari. Replies are never written in Devanagari.
- **Technical vocabulary**: one list of interview terms (memory/OS, networking, databases, DSA, web/cloud, AI/ML) biases dictation, the offline engine and Whisper toward the right spelling of spoken acronyms.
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

The unit suite covers provider catalogs, SSE/error parsing, rate-limit retries, Keychain storage and migration, transcription engine helpers (Groq key check, WAV encoding, hallucination guard), the Hinglish converter, question merging, hotkeys, system prompts, project context routing, transcript buffering, window geometry, and PCM audio conversion. ScreenCaptureKit, TCC prompts, and real microphone input are not exercised by automated tests.

## Package as DMG

```bash
./build_dmg.sh
```

Uses only macOS built-ins (`xcodebuild`, `codesign`, `hdiutil`, `notarytool`). The DMG is written to `build/AskBar.dmg`.

Signing is picked automatically:

- **Developer ID Application** certificate in your keychain → hardened-runtime signature with `AskBar/AskBar.entitlements`, then the DMG is notarized and stapled so it opens with a plain double-click. Store notary credentials once: `xcrun notarytool store-credentials askbar-notary --apple-id … --team-id … --password …` (override with `SIGN_IDENTITY=…` / `NOTARY_PROFILE=…`).
- Otherwise the **AskBar Local Signing** identity (below) or ad-hoc. These DMGs are not notarized and include the *How to open AskBar.txt* first-launch note.

## Keep permissions across rebuilds (recommended)

macOS ties Screen Recording, Microphone, and Speech grants to the app's code signature. Ad-hoc rebuilds create a new signature, so macOS can ask again. Create a one-time local signing identity:

```bash
sudo ./setup-signing.sh
./build_dmg.sh
```

The script creates an **AskBar Local Signing** certificate in your login keychain. `build_dmg.sh` detects it automatically and uses it for every build. This is adapted from Stealth's MIT-licensed signing setup.

## First-launch permissions

1. **Microphone** + **Speech Recognition** — prompted the first time you tap the mic. Approve both.
2. **Screen & System Audio Recording** — prompted the first time you enable Meeting Mode or solve the screen.
   - System Settings → Privacy & Security → **Screen & System Audio Recording** → enable AskBar.
   - macOS will ask you to relaunch AskBar after enabling.
3. **Input Monitoring** — only for **double-tap ⌘**. Settings → General has an *Open Input Monitoring Settings* button; turn the feature off there if you don't want it.

> The hotkeys use the Carbon API and do **not** require Accessibility permission. Double-tap ⌘ uses a listen-only event tap and never records what you type.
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
   - DeepSeek — https://platform.deepseek.com/api_keys

Keys are stored in the **macOS Keychain**, not in the preferences file. Keys written by older AskBar builds are migrated automatically the first time they are read.

Each provider row has a **Test connection** button. It saves the key, sends one tiny request using the selected model, and reports whether the key/model work before you rely on them in a meeting.

### Optional: more accurate meeting transcription

1. Settings → **Meeting** → *Transcription accuracy* → set **Meeting transcription engine** to **Groq → WhisperKit**.
2. Paste a Groq key (starts with `gsk_`, free at https://console.groq.com/keys). Leave the field empty to reuse the Groq provider key from the API Keys tab. The key is stored in the Keychain.
3. Optionally click **Download** to get the on-device WhisperKit model (≈ 630 MB, saved under `~/Library/Application Support/AskBar/WhisperKit`). It is used when Groq is unavailable or rate-limited, and loads automatically when Meeting Mode starts.

The section shows the Groq status and which engine transcribed the last question. Without a Groq key or the WhisperKit model, the engine falls back to the offline Qwen3-ASR transcription.

## Privacy

- **API keys** live in the Keychain and are sent only to the provider you select.
- **Voice input** uses Apple's speech recognition. **Meeting Mode** runs 100% locally by default via the bundled `CrispASR` + `Qwen3-ASR-0.6B` + Silero VAD models — no meeting audio is sent to a speech server. Only if you choose the **Groq → WhisperKit** engine and a Groq key is available is the audio of each utterance sent to Groq; WhisperKit runs on-device.
- **Meeting Mode** captures call audio through ScreenCaptureKit. If none of the supported call apps is running, it falls back to all system audio on the display; the UI shows a warning when that happens. AskBar excludes its own windows and audio from capture.
- **Solve the screen** captures straight into memory: no file, no clipboard, no screenshot sound. Text is recognised on-device; the image is sent only to the selected provider, only for models that accept images, and is not kept after the request.
- **Projects** are stored under Application Support. Relevant file excerpts and the project brief are sent to the selected provider only for questions about that project. The optional GitHub token lives in the Keychain.
- **Prompts and meeting context** are sent to the selected AI provider (Claude, OpenAI, Groq, Gemini, OpenRouter, NVIDIA, or DeepSeek).

## Known limitations

- Meeting Mode transcribes the other side of the call; your microphone is used for dictation, not as a continuous "You" meeting track yet.
- Meeting transcription language is English (India) by default. Hinglish uses Qwen3-ASR with an English prefill and Roman-script context prompt (Whisper uses Hindi and the Hinglish converter); Hindi/Hinglish replies are given in Roman Hinglish.
- "Reply to each utterance" makes one paid API request per speaker pause. Turn it off in the Meeting Mode popover if you only want timer-based suggestions.
- No launch-at-login or auto-update yet. Release DMGs are notarized only when built with a Developer ID certificate; otherwise Gatekeeper blocks the first launch (see **Download**).

## Usage

- **⌘⇧Space** — toggle the bar
- **⌘⇧V** — open the bar and immediately start dictation (can be disabled in Settings)
- **⌥Space / ⌥R / ⌥F** — while Meeting Mode is listening: Reply / Recap / Follow-up. Change these in Settings → General → Meeting suggestions.
- **⌥⇧S** or the **camera button** — solve the question on screen. Change the shortcut in Settings → General → Hotkey.
- **Double-tap ⌘** — hide / show the bar (needs Input Monitoring; can be turned off in Settings → General)
- **Return** — send the query
- **Esc** — stop dictation and hide the bar
- **Mic button** — dictate (auto-stops on silence, auto-sends after stop)
- **Person-wave pill** — open Meeting Mode controls (listen, auto-respond per utterance, auto-suggest on a timer)
- **Chevron ⌃ / Answer pill** — minimise the conversation to the bar / bring it back
- Drag the bar (or its **≡** handle) to reposition; drag its edges or the corner grip under an answer to resize. Position and size are remembered (menu → **Reset Bar Position** restores both).

## Releasing a new build

```bash
./build_dmg.sh
gh release create v1.0 --title "AskBar v1.0" --generate-notes build/AskBar.dmg
```

The `Download` link in this README always points at `releases/latest/download/AskBar.dmg`, so it auto-updates with each release.
