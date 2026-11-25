# Office Companion Hub Integration

> **Document type:** App implementation, verification & runbook
> **Audience:** Eddie + AI agents working on EvenDemoApp
> **Owning backend contract:** [../../office-companion/docs/hub-contract.md](../../office-companion/docs/hub-contract.md), [../../office-companion/docs/mac-voice-queue.md](../../office-companion/docs/mac-voice-queue.md)

## Overview

Even Companion is now a client of the shared **Office Companion hub** on DeepThought (`https://deepthought.tail082c0b.ts.net:9448`). Reasoning runs on DeepThought through `/v1/converse`, while interactive speech-to-text and text-to-speech route through Hatchet to the M1 Mac (`/v1/voice/transcribe`, `/v1/voice/speak`, `/v1/voice/voices`).

Even Companion makes **no direct calls** to OpenAI, Speaches (`:56478`), or Ollama (`:11434`). Saved recordings (`Capture` mode and phone-mic `Record`) remain completely separate: they still write 16 kHz mono WAVs to `Recordings/Even Companion/` for Syncthing and Mac transcription.

## Entry-point mapping

| Even entry point | Trigger | Hub routes used | Mode / presentation |
|---|---|---|---|
| **Chat mode** (`ChatService`) | Glasses tilt-up / tilt-down (`F5 02`/`03`), Watch `ask.start`/`ask.stop` | `POST /v1/warm`, `POST /v1/voice/transcribe`, `POST /v1/converse` (SSE), `POST /v1/voice/speak`, `POST /v1/converse/cancel`, `DELETE /v1/sessions/{id}` | `mode: "voice"`, `client.kind: "even"`. Hub `session_id` preserved across turns until mode exit. Single-page `0x4E` full-width or tap-paginated `0x4E` (`F5 01` L/R). Optional WAV playback on phone/earbuds. `F5 00` cancels active turn/speech or closes display. |
| **Glance Quick Ask** (`GlanceAssistantService`) | Glasses left-hold (`F5 17`/`18`), Watch `ask.start`/`ask.stop` | Same hub routes | `mode: "voice"`, ephemeral 4-minute hub session (`DELETE /v1/sessions/{id}` on expiry/reset). Paginated `0x4E` display + `F5 01` L/R paging + `F5 00` cancel/close. |
| **Office Assistant** (`AssistantPage` / `PhoneAssistantService`) | Home screen "Office Assistant" card | `GET /healthz`, `GET /v1/whoami`, `GET /v1/voice/voices`, `POST /v1/warm`, `POST /v1/voice/transcribe`, `POST /v1/converse`, `POST /v1/voice/speak`, `POST /v1/converse/cancel`, `DELETE /v1/sessions/{id}` | Typed turns (`mode: "text"` — supports 10-item lists and consequential Home Assistant scripts) + phone push-to-talk (`mode: "voice"` using temp cache WAV, never `Recordings/`). Shows grounding, source provenance/ages, full screen-only `detail` blocks (e.g. T3 agent messages), Stop/Cancel button, WAV replay, and optional glasses mirroring. |
| **QuickNote STT** (`QuickNoteCaptureService`) | Right-temple long-press (`0x21` / `0x1E`) | `POST /v1/voice/transcribe` | Transcribes decoded WAV via the hub; temp WAV always deleted in `finally`. Local cleanup + `QuickNoteClassifier` categorisation (no OpenAI call). |
| **Saved Recordings** (`CaptureService`, `PhoneCaptureService`, `WavRecordingStore`) | Capture tilt-up / Home screen Record / Watch `record.start` | **None** (unchanged) | Saves to `Recordings/Even Companion/` via MediaStore; synced independently via Syncthing. Single-mic exclusion enforced across all recorders and voice assistant inputs. |

## Capability gaps & design notes

1. **No hub backend changes were required.** Pre-flight verification from the S24 Ultra confirmed `GET /v1/whoami` already returns `authenticated: true` with scopes `["converse", "read", "sensitive"]` via Tailscale Serve, `GET /v1/voice/voices` returns `{"default":"Samantha","voices":["Samantha"]}`, and `POST /v1/converse` already accepts `client: {"kind": "even"}`.
2. **QuickNote LLM tidying (`QuickNoteTidyService`):** The Office hub does not provide a note-tidying/JSON-classification endpoint. Rather than adding a new backend route or keeping a cloud OpenAI call, `QuickNoteTidyService` now runs locally with `QuickNoteClassifier` so QuickNote transcripts stay on our machines.
3. **One shared Mac voice slot:** `HubSpeechPlayer` never sends two concurrent `/v1/voice/speak` requests; it starts synthesising sentence `i + 1` only after sentence `i`'s WAV download finishes (while sentence `i` plays aloud via Android `MediaPlayer` using in-memory `MediaDataSource`). No automatic retries occur on `429 busy`, `503 speech_unavailable`, timeouts, or disconnects.

## Configuration

- **Default hub URL:** `https://deepthought.tail082c0b.ts.net:9448` (override at build time with `--dart-define=OFFICE_HUB_BASE_URL=...` or at runtime in **Settings -> Office Companion Hub**).
- **Authorisation:** Handled automatically by Tailscale Serve (`via: "tailscale"`). Even Companion stores and sends no bearer tokens or API keys. Legacy OpenAI/Speaches/Hermes keys are purged idempotently on startup (`AppSettingsStore.init`).
- **Voice selection:** Fetched dynamically from `GET /v1/voice/voices` (currently `Samantha` returning `audio/wav`). Stale saved voice names (e.g. Kokoro IDs) automatically fall back to the hub default.
- **Spoken replies:** Global instant toggle (**off by default** — text only on glasses and phone; toggle on when using headphones). Available directly on the **Home** screen (Office Assistant card), the **Office Assistant** top bar, and **Settings -> Office Companion Hub**. Turning it off immediately stops any active WAV playback and skips `/v1/voice/speak` calls across Chat, Quick Ask, and Phone Assistant.

## Debug verification commands

Debuggable builds register `com.eddie.evencompanion.OFFICE_ASK` (`AssistantDebugBridge.kt`, logcat tag `G1Office` and `G1Audio`):

```bash
# Install debug APK and launch app
adb install -r build/app/outputs/flutter-apk/app-debug.apk
adb shell am start -n com.eddie.evencompanion/.MainActivity

# 1. Auth & Mac voice discovery
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd whoami
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd voices

# 2. Representative Office queries + follow-up in same session
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd ask --es text "What's waiting on me?" --es target chat --ez speak true
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd ask --es text "Tell me about the first one" --es target chat --ez speak false

# 3. Real WAV -> Mac STT -> Hub -> Glasses -> Mac WAV playback round trip
adb shell "curl -sS -X POST -H 'Content-Type: application/json' -d '{\"text\":\"What is waiting on me?\"}' https://deepthought.tail082c0b.ts.net:9448/v1/voice/speak -o /sdcard/Android/data/com.eddie.evencompanion/cache/test_q.wav"
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd ask_wav --es target chat --es wav /sdcard/Android/data/com.eddie.evencompanion/cache/test_q.wav --ez speak true

# 4. Cancellation and unreachable/offline check
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd cancel --es target chat
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd set_url --es url http://127.0.0.1:1
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd ask --es text "Hello"
adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK --es cmd set_url --es url ""
```

## Verification evidence (2026-11-24 / 2026-11-25)

- **Static & no-direct-backend check:** `grep -rnE "56478|11434|api\.openai\.com|ollama|speaches|OPENAI_API_KEY" lib/ android/app/src/main/` -> `NONE FOUND`.
- **`flutter analyze` on all touched Dart files:** `No issues found!`.
- **Dart unit tests (`flutter test test/services/`):** 120 passing (1 skipped real-trace replay test), including new suites:
  - `test/services/office_hub_config_test.dart`
  - `test/services/office_hub_client_test.dart` (SSE framing, `client.kind: "even"`, `audio/wav`, `Samantha` voice resolution, `429 busy`, `503 speech_unavailable`, interrupted stream, zero retries, no `Authorization` header, cancel/forget)
  - `test/services/glasses_answer_paginator_test.dart` (single-page vs tap-paginated 5-line pages, caveats preserved, `summary` labels, screen-only `detail` redirection to phone, error cards)
  - `test/services/hub_speech_player_test.dart` (sequential WAV playback, max 1 concurrent Mac speak call, immediate barge-in stop, busy handling without retry)
  - `test/services/office_conversation_session_test.dart` (multi-turn `session_id` reuse, `POST /v1/converse/cancel`, `DELETE /v1/sessions/{id}`, temp WAV cleanup on failure)
- **Kotlin unit tests (`cd android && ./gradlew :app:testDebugUnitTest`):** `BUILD SUCCESSFUL`.
- **Android debug build (`flutter build apk --debug`):** `✓ Built build/app/outputs/flutter-apk/app-debug.apk`.
- **Live on-device verification on S24 Ultra (`R3CX80KYJBX`) + Even G1 (`Even G1_71_R_C719EC` / `Even G1_71_L_350E0F`):**
  - `GET /v1/whoami` -> `{"authenticated":true,"device":"eddie's s24 ultra","via":"tailscale","scopes":["converse","read","sensitive"],"reason":null}`
  - `GET /v1/voice/voices` -> `{"default":"Samantha","voices":["Samantha"]}`
  - `Recordings/Even Companion/` untouched (`.stfolder`, `.stignore`, `.stversions`, and existing saved WAV intact).
  - Installed `app-debug.apk` on the S24 Ultra (including the global **Spoken responses** toggle, default OFF) and confirmed working end-to-end on phone and glasses (2026-11-25).

## Rollback instructions

1. **App rollback:** Check out the commit immediately prior to this migration (`git checkout HEAD~1 -- .` or reinstall the previously built APK via `adb install -r -d <previous-apk>`) and re-enter any previously used OpenAI key if reverting to the old direct backend.
2. **Hub speech backend rollback (independent of Even):** On DeepThought, follow [../../office-companion/docs/mac-voice-queue.md](../../office-companion/docs/mac-voice-queue.md) § "Deployment and rollback" (remove `COMPANION_HUB_SPEECH_BACKEND=queue` drop-in and restart `companion-hub`). Even Companion's `AudioPlaybackHelper` plays both `audio/wav` (Mac queue) and `audio/mpeg` (direct mode) and discovers voices dynamically from `GET /v1/voice/voices`, so no app change is needed if the hub switches speech backends.
