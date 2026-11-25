# Current Behaviour

> **Document type:** App implementation
> **Audience:** Eddie + AI agents working on the EvenDemoApp codebase
> **Evidence basis:** App source code + capture-driven design decisions

This file describes what the app currently does from a user and runtime point of view.

It is intentionally separate from:
- [current-architecture.md](current-architecture.md): structure and ownership
- [protocol-reference.md](protocol-reference.md): wire-level G1 BLE command catalogue
- [investigation-notes.md](investigation-notes.md): exploratory findings and hypotheses

## Current mode summary

### Glance
- default and most mature mode
- Android notifications can auto-pop into the glasses
- tilt-up recalls or advances recent notifications
- left-hold while idle triggers a lightweight assistant shortcut
- double tap closes the current visible item

### Capture
- records glasses mic audio and saves WAV to the public recordings collection
- live recording HUD pushed via `0x4E` every 5 s: idle state, animated
  recording indicator with elapsed time, save confirmation on stop
- recordings list UI (`RecordingsPage`) lets the user browse, rename, share,
  and delete past recordings without leaving the app
- practically usable; stop/save semantics and recordings-list behaviour
  benefit from continued real-world validation

### Navigate
- two paths onto the firmware `0x0a` navigation card: the **walking navigator**
  (main path; a Google Maps share starts a trip, route data from `cartographer`)
  and the **Google Maps notification fallback** (blank maps and a built-in arrow)
- the walking navigator passed a live walk on 2026-11-07; the fallback has not
  been device-tested since its rewrite
- still needs longer real-world walking validation
- region sync (2026-11-07): trips route on whichever `cartographer` region holds
  them; the regions page syncs, pins, renames and deletes regions, and a share
  outside every region offers a sync from a phone notification

### Chat & Office Assistant
- voice-driven conversational mode on glasses plus a phone **Office Assistant** screen (`AssistantPage`)
- backed by the shared **Office Companion hub** on DeepThought (`https://deepthought.tail082c0b.ts.net:9448`, Tailscale device auth) with speech routed to the M1 Mac (`/v1/voice/transcribe`, `/v1/voice/speak`, `/v1/voice/voices`)
- answers render on paginated `0x4E` screens (`F5 01` L/R paging when multi-page), with an optional global **Spoken responses** toggle (off by default — text only unless switched on)

### QuickNote
- right-temple long-press records audio on-glasses
- on release, the app receives the notes-list metadata (`0x21`), requests
  the audio stream, receives LC3-encoded chunks, decodes to PCM, writes a
  temp WAV file (deleted in `finally`), transcribes via the Office hub's Mac
  speech route (`POST /v1/voice/transcribe`), and stores the note in SQLite
- pipeline is implemented and working end-to-end
- the wire protocol is documented in
  [protocol-reference.md](protocol-reference.md) § "QuickNote protocol family"
- notes are stored via `NotesStore` (SQLite); `QuickNoteTidyService` runs a
  local cleanup and categorisation pass (`QuickNoteClassifier`) asynchronously
  after the raw transcript is inserted and updates `transcript_clean` and
  `category` into `shopping`, `todo`, or `notes` (default)
- **auto-categorisation:** every captured note is automatically assigned to one
  of three categories — `Shopping`, `To Do`, or `Notes` — by
  `QuickNoteClassifier` locally (no external OpenAI call)
- **notes UI is live:** `NotesPage` (`lib/views/notes_page.dart`) shows three
  tabs — `Shopping`, `To Do`, `Notes` — each with a badge showing the count of
  active notes in that category. Swipe-to-delete (undo snackbar), active/done
  status toggle, and expand/collapse for raw vs clean transcript comparison are
  available on all tabs. Notes can be moved between categories via the trailing
  overflow menu (`⋮`) → bottom sheet category picker.
  The HomePage shows a Notes card with a per-category breakdown; tapping it
  opens `NotesPage`
- WAV files are also retained in the app's external storage under `quicknote/`
  and can be pulled via `adb pull`
- **persisted `0x21` baseline:** the most recent 42-byte `0x21` payload is
  saved to SharedPreferences (`quicknote.last_cmd21_payload`) and restored on
  the first `0x21` after app restart, so the diff detection correctly
  identifies which note changed even after a restart
- **auto-sync of unknown notes:** on the first `0x21` after launch, the app
  compares all firmware note UIDs against the local store. Any UID not found
  locally is fetched, decoded, transcribed, and saved automatically — catching
  notes recorded via the official Even Realities app or while the companion app
  was closed. One-shot per launch; 2 s between fetches
- current status: pipeline and UI both implemented; notes management is usable

### Quick mode switching
- available from the persistent Android notification
- available from the app UI mode selector
- *(inactive)* narrow idle-only right-hold POC via right-leg `R21` — superseded
  by the `F5 20` double-tap path. Right-hold is now consumed by the QuickNote
  pipeline rather than mode switching.
  See [FINDINGS-taps.md](FINDINGS-taps.md)
- available via double-tap on either temple, contingent on the official
  Even Realities app's "double-tap action" being any host-handled feature
  (Transcribe / Translate / Teleprompter all work); the firmware then emits
  `F5 20`, which the companion app routes to a passive mode cycle. Setting
  the action to Dashboard or None makes the gesture firmware-only and the
  cycle stops working. See "Double-tap mode switch" below

## Glance mode

Glance is currently the main working user-facing feature.

### Display format

Glance is text-only by design:

```text
14:32  |  85%
AppName  ·  09:47
Notification body
```

Line 1 is the current wall-clock time, separated from the glasses battery
percentage by `  |  ` (space-pipe-space). Line 2 combines the notification
source and the time the notification was originally posted on the phone
(`HH:MM`, 24-hour, zero-padded, local time — sourced from
`CompanionNotification.postedAt`), separated by `  ·  ` (space-mid-dot-space).
Line 3 is the notification body; longer messages wrap naturally via
`TextService` rather than being truncated.

When a media notification is currently active (see "Current notification
policy" below for classification details), a third segment is appended to line
1 via a second `  |  ` separator:

```text
12:41  |  100%  |  ▶ Green Day - Dookie
WhatsApp  ·  14:23
Hey are you coming to the meeting?
```

The media segment is formatted as `▶ Artist - Track` and is truncated with
`...` to fit within the 43-character display width. Media state is held in
`_currentMedia` inside `GlanceService`, updated live as media notifications
arrive, and cleared when the source notification is removed (i.e. playback
stops). Media notifications do not appear in lines 2–3 of the Glance feed;
they are absorbed into line 1 only.

### Call HUD

When an active phone call is in progress and the Glance carousel display times
out (or is dismissed), the glasses show a persistent two-line call surface
rather than going blank:

```text
Ongoing call: Andy Hulbert
Call time: 35:12
```

Duration is formatted as `M:SS` up to 59:59, then `H:MM:SS` once the call
exceeds one hour. It is computed locally in Dart by subtracting the call
connect timestamp (`CompanionNotification.connectedAt`, sourced from
`notification.when` as set by Samsung's in-call UI) from `DateTime.now()`,
driven by a 1 Hz timer. Samsung does not re-post the in-call notification every
second, so duration is not derivable from notification updates — the local
timer is the correct approach.

Caller name is taken from `android.title` in the notification extras
(`com.samsung.android.incallui` package).

Interactions while the call HUD is showing:
- Tilt-up: exits the call HUD and opens the normal notification carousel
- Tilt-down or carousel timeout: returns to the call HUD
- Call ends: the notification is removed, the timer stops, and the HUD clears

The Glance assistant is not available while the call HUD is visible (the HUD
counts as an active display, blocking the left-hold assistant trigger).

When the last carousel notification is dismissed mid-call (via tilt-up),
`GlanceService` detects the idle state and activates the call HUD idle surface
automatically rather than going blank (commit d4f0f0e, 2026-05-18).

If the glasses have not yet pushed a battery reading (e.g. immediately after
connect, before the first `F5 0A`), the battery field is omitted and line 1 is
the wall-clock time alone:

```text
14:32
AppName  ·  09:47
Notification body
```

The idle / "No notifications" branch is unchanged — it still renders:

```text
14:32
--
No notifications
```

It deliberately does not use the bitmap dashboard path because text is much faster and better for ambient notification use.

### Current behaviour

- new notifications can auto-pop into the glasses
- proactive auto-pop does not dismiss the phone notification
- deliberate tilt-up shows the most recent notification
- the first tilt-up from true idle into Glance recall is intent-gated for `500ms`
- tilt-up recall renders on the tap-enabled surface (`0x4E` status `0x31`
  then `0x51`, see `protocol-reference.md` "Recipe: tap-enabled text
  surface"); auto-pops and the call HUD stay on the full-width `0x71` surface.
  Opening the recall shows the firmware's "Even AI Listening" screen briefly.
  `GlanceService.tapPagingEnabled = false` restores the old full-width recall
- while the recall is up (implemented 2026-11-06, device test pending):
  - right single tap = read, next
  - left single tap = back one
  - repeated tilt-up advances like a right tap
  - past the oldest notification an "End of notifications" card shows; a
    further right tap or tilt-up closes
  - a notification only auto-popped is claimed by the first advance rather
    than skipped
- dismissal is deferred: normal notifications shown during the recall are
  dismissed on the phone (and dropped from the local queue) only when the
  carousel closes - double tap (`F5 00`), tilt-down timeout, end card or mode
  switch - so left tap can return to anything paged past in that session.
  Protected and ongoing notifications are never dismissed, as before. A
  transport drop forgets the read state without dismissing anything
- new notifications arriving while the recall is up are queued at the front
  without moving the user off the item being read
- `F5 00` closes the active Glance item, except within 800 ms of our own
  `0x18` clear or tap-surface open, where it is treated as self-inflicted and
  ignored (all modes)
- timeout clears the active display after a short interval — unless a call is
  active, in which case the display transitions to the call HUD rather than
  going blank (see "Call HUD" in "Display format" above)

### Glance assistant

- only available while current mode is `Glance`
- only triggers when Glance is idle / forward-facing
- does not trigger while a Glance notification is visible
- does not trigger while the call HUD is showing (the HUD sets `_isVisible = true`, so `hasActiveDisplay` is true and the left-hold assistant path is blocked)
- does not switch into Chat mode
- uses the firmware-native listening overlay during left-hold
- on release, the app:
  - finalises the temp WAV (always deleted in `finally`)
  - transcribes speech via the Office Companion hub (`POST /v1/voice/transcribe` -> M1 Mac)
  - streams the reply from `POST /v1/converse` (`mode: "voice"`, `client.kind: "even"`) with live status cards (`Transcribing...`, `Checking <source>...`, `Thinking...`)
  - renders paginated `0x4E` pages (`F5 01` L/R paging when multi-page; `F5 00` cancels or closes)
  - speaks the reply aloud via Mac WAV synthesis only when the global **Spoken responses** toggle is enabled (off by default)
  - clears single-page responses after a short timeout (or keeps multi-page replies open while paging)

### Glance assistant context model

- the first Glance assistant ask starts an ephemeral in-memory mini-session
- follow-up asks within a short inactivity window reuse that same context
- the current expiry is about 4 minutes of inactivity
- this context is separate from full Chat mode
- it is not stored in the persistent Chat log

### Current caveats

- heavy notification churn can still stress left/right synchronisation
- new notifications are now queued if one is already visible, rather than interrupting the current display

### Current filtering

At notification-ingestion time, noisy system notifications are filtered out, including:
- `System UI`
- charging/battery churn

### Current notification policy

Glance now applies six notification dispositions:
- `blocked`: never shown
- `suppressed`: not shown in the ordinary Glance queue
- `callAbsorbed`: not queued in the Glance carousel; routed to the call idle
  surface (see "Call HUD" in "Display format" above). `shouldBlockFromGlance`
  returns `true` for this disposition. Call state is cleared when the source
  notification is removed.
- `protected`: shown in the queue but never dismissed by Glance gestures
- `normal`: shown and dismissible
- `mediaAbsorbed`: not queued in the Glance carousel; absorbed into the Glance
  time line as the media suffix on line 1 (see "Display format" above).
  `shouldBlockFromGlance` returns `true` for this disposition. Media state is
  cleared when the source notification is removed.

Classification into `mediaAbsorbed` uses two-tier detection:
1. Auto-detect: notification has `isMediaStyle == true` **and** either
   `category == 'transport'` or `channelId` contains `media`, `playback`, or
   `transport`.
2. Per-app override: the "Now Playing" toggle in Settings → Notification
   Filters sets `media_override` in SQLite, forcing the classification
   regardless of style/channel heuristics.

Applies to streaming apps such as Spotify, YouTube Music, Podcast Addict, and
YouTube when they post media-style notifications.

Current handling:
- blocked:
  - companion app notifications
- callAbsorbed:
  - active phone call notifications (`com.samsung.android.incallui`, `isOngoing == true`, `category == 'call'` or `CallStyle` template) — routed to the call idle surface rather than the carousel
- protected:
  - YouTube notifications
  - pinned/live score notifications (Google app pinned live score and Samsung AOD sports wrapper)
- suppressed:
  - most ongoing notifications (call notifications are intercepted before this rule applies)
  - low-value `Open on phone` / `Open your phone for details` style handoff notifications
  - user-suppressed packages such as SmartThings / Samsung Camera when toggled off

Current safety rules:
- protected notifications are never dismissed by Glance gestures
- ongoing notifications are never dismissed by Glance gestures

### Current package suppression controls

- the Settings screen includes a `Notification Filters` section
- it shows recently seen packages
- each package row now has two toggles:
  - **Now Playing** — enables `mediaAbsorbed` classification for that package,
    absorbing its notifications into the Glance time line instead of the
    carousel; stored as `media_override` in SQLite (DB v2,
    `notification_settings_store.dart`)
  - **Mute** — suppresses the package entirely from Glance
- built-in noisy-package suppression seeds currently include SmartThings and Samsung Camera

### Firmware Settings (Settings screen)

Below `Notification Filters` and above `Permissions`, the Settings screen
exposes two dropdowns that write persisted-on-glasses choices via BLE:

- **Tilt-up behaviour**
  - `Companion app behaviour` — sends `0x08 06 00 00 03 02`. The firmware
    does not show its own dashboard on tilt-up; the glasses still emit
    `F5 02` / `F5 03` and the companion app drives any visible response.
  - `Even firmware dashboard` — sends `0x08 06 00 00 03 00`. The firmware's
    own dashboard appears on tilt-up.

- **Double-tap behaviour**
  - `Companion app mode switch` — sends `0x26 06 00 <seq> 05 05`. Configures
    the firmware's double-tap action to "transcribe" so it fires `F5 20`,
    which the companion app routes to a passive mode cycle.
  - `Even firmware dashboard` — sends `0x26 06 00 <seq> 05 04`. Double-tap
    opens the firmware's dashboard locally; no `F5 20` fires.
  - `Do nothing` — sends `0x26 06 00 <seq> 05 00`. Only `F5 00` fires when
    double-tap closes an already-active feature.

Behavioural notes:
- Both dropdowns are disabled while the glasses are disconnected.
- The chosen values persist on the glasses themselves (they survive an app
  uninstall) and are also remembered locally so the dropdown shows the last
  pick after an app restart.
- The companion app **re-pushes these on every BLE reconnect**, overriding
  whatever the official Even Realities app may have set while disconnected.
  This applies to brightness level, auto-brightness, tilt-up behaviour, and
  double-tap action. Only settings that have been interacted with at least
  once in this app are pushed — never-touched settings are left at the
  firmware's current value. See `current-architecture.md` — "Authoritative
  settings model" for the full design rationale.

## Capture mode

Capture is practically usable for real-world recording sessions. The live HUD and recordings list shipped with v1.2.0+10 (2026-05-18).

### Intended behaviour

- idle + tilt-up → start recording after a `500ms` intent gate
- **recording + tilt-up → no-op** (was: stop and save — disabled to prevent
  accidental stops, e.g. looking up while recording)
- recording + double-tap → stop and save
- idle + double-tap → no-op
- mode-switch double-tap (`F5 20`) is blocked during active recording — the
  defensive guard in `handleDoubleTapModeSwitch` refuses the gesture while
  `_isRecording` is true

### HUD states

The glasses display is updated via `0x4E` every 5 seconds during a Capture session.

**Idle:**
```
Capture ready
Tilt up to record
```

**Recording:** pulse character cycles `*` → `#` → `.` on each 5-second tick.
```
* REC  03:30
```
Elapsed time is formatted as `MM:SS` up to 59:59, then `H:MM:SS`. The HUD
refreshes every 5 s in-flight.

**Save confirmation** (shown for 5 s then auto-clears):
```
Saved 12m 34s
Capture-2026-05-18-14-32.wav
```

Feature flag `useStaticRecFallback` (default `false`) — if HUD refreshes are
found to interfere with inbound audio in future testing, flipping this to
`true` reverts the recording state to a single one-shot `REC` send with no
further refresh.

### Filename pattern

New recordings: `Capture-<YYYY-MM-DD-HH-mm>.wav`
(example: `Capture-2026-05-18-14-32.wav`)

The older pattern `capture_<YYYYMMDD_HHMMSS>.wav` is still parsed correctly
by the Recording model's dual-regex parser — files recorded before v1.2.0+10
appear in the recordings list without any migration.

### Recordings list

`RecordingsPage` provides an in-app view of all recordings:
- backed by MediaStore queries (no local database); files live under
  `Internal storage/Recordings/Even Companion`
- most-recent-first ordering
- per-row: date/time, duration, filename, popup menu
- popup actions: **Rename** (prefix only — timestamp suffix always preserved),
  **Share** (system share intent), **Delete** (confirmation dialog)
- accessible via a card on the Home page, between Notes and Chat history

### Current technical status

- native LC3 decode path in use
- decoded PCM published to the public Android recordings collection
- saved WAV files appear in `Internal storage/Recordings/Even Companion`
- Flutter/native bridge handles `listRecordings`, `renameRecording`,
  `deleteRecording`, `shareRecording` via MediaStore platform-channel methods

### Current caveat

Whether the glasses mic session stops cleanly in practice across all
real-world scenarios (e.g. range drops mid-recording) still benefits from
continued validation.

## Navigate mode

Navigate drives the firmware `0x0a` navigation card. Both paths share one
glasses-side lifecycle owner, `NavCardSession`
([lib/services/nav_card_session.dart](../lib/services/nav_card_session.dart)).

### Paths

- **Walking navigator (main path).** Sharing a destination from Google Maps to
  the app starts a trip. The app fetches a route bundle from `cartographer`
  (schema in [cartographer-contract.md](cartographer-contract.md)), tracks GPS
  progress, and shows TRIP_STATUS text, the firmware's built-in arrow, the
  route tile on both maps and a position marker. Tiles are swapped as progress
  moves along the route. Plan and phase status:
  [plans/navigate-v1-cartographer.md](plans/navigate-v1-cartographer.md).
- **Regions.** Routing works only inside a synced `cartographer` region
  (~10 x 10 km). The route request omits `region_id`; the server picks the
  smallest region holding both ends, else `no_region`. The home page's
  "Regions" entry opens a list (cached for offline) with pin, rename and
  delete; "Sync current location" takes one phone fix and starts a server
  build. Builds are polled on Android by WorkManager, so the phone can be
  pocketed, and finish with a "Region ready" or "Region sync failed"
  notification. Unpinned regions expire after 30 days unused (server side).
  On a share, the destination is checked against the cached list, then the
  origin after the first fix. Outside every region: a "Walk: outside synced
  areas" glasses card plus a "Sync this area?" phone notification whose
  action builds a region there with the app closed, named from the shared
  place (Samsung hides the action until the notification is expanded). A walk
  spanning two regions shows "Walk: spans two areas"; a build already running
  shows "Walk: area still syncing". A reroute that gets `no_region` mid-walk
  (walked out of the region) keeps the current route and only logs it. Plan:
  [plans/region-sync.md](plans/region-sync.md).
- **Google Maps notification fallback.** With Navigate active and no trip
  started from a share, real turn-by-turn Google Maps notifications are
  ingested. The card is booted with blank maps, and TRIP_STATUS carries the
  parsed notification text, the firmware's built-in arrow chosen by
  `classifyManoeuvre` (parsing `navIconSource` and instruction text), and the
  marker centred at (244, 68). The generated `MAP_OVERVIEW` arrow and the
  notification-PNG icon conversion are retired.

### Card lifecycle (both paths)

- boot: `0x18` clear, ~400 ms, INIT to both lenses, SYNC to the master, mini-map
  then panoramic map (right lens's final packet only after the left has acked
  its own), SYNC to the master
- keepalive: master-only SYNC every 5 s. A master echo with byte 5 = 0 means
  nav is not running; two consecutive such echoes (keepalive SYNCs only, not
  during a boot or map transfer) make the owner re-boot the card
- updates (fallback path): TRIP_STATUS only, no per-update SYNC and no 1 s
  poller
- end: the walking navigator sends ARRIVED (status 2) then EXIT on arrival.
  The fallback sends no ARRIVED; when Google Maps removes its notification the
  session ends with EXIT
- the idle prompt ("Open Google Maps to start navigation") is never sent on
  mode entry

### Reconnect behaviour

- after a BLE reconnect, `CompanionController` transport recovery asks the
  active nav path to re-boot the card (the walking navigator on the tile for
  the current progress; the fallback via
  `NavigateService.resyncAfterReconnect()`)
- the "Reconnected" title card is skipped while a nav card is live
- `Confirmed` 2026-11-07 (desk replay, walking navigator): an 8 s Bluetooth
  drop mid-trip showed the firmware's "navigation service lost"; the app
  reconnected, re-booted the card on the current tile, the trip continued and
  arrival sent ARRIVED then EXIT. Not yet verified for the fallback path

### Other behaviour

- ordinary Glance notifications are suppressed or deprioritised while navigating
- on mode entry, a "Navigate" title card is shown for ~500 ms **only when
  no nav instruction is currently held**. When an instruction is already in
  hand, the title card is suppressed entirely, as a clear sequence landing
  during a boot would cancel the nav session start

### Current caveats

- Some Google Maps updates still map the wrong source text into the
  `turnDistance` field on the fallback path.
- The fallback path has not been device-tested since its rewrite onto
  `NavCardSession` (2026-11-07).
- Walking navigator: only a short live walk so far, no roundabout.
- Fallback depends on how stable Google Maps notification updates are on the
  real phone/device configuration.

## Chat mode & Office Assistant

Chat mode, Glance Quick Ask, QuickNote speech-to-text, and the phone **Office Assistant** screen all share the **Office Companion hub** on DeepThought (`https://deepthought.tail082c0b.ts.net:9448`) with Mac speech routing (`Samantha` WAV synthesis and Mac Whisper transcription). Full contract mapping, verification evidence, and rollback instructions live in [office-hub-integration.md](office-hub-integration.md).

### Gesture flow (glasses Chat mode)

- entering Chat mode warms the hub (`POST /v1/warm`) and shows `Chat ready` / `Tilt up to talk`
- tilt up starts listening from the glasses mic (after the `500ms` intent gate, subject to single-mic exclusion)
- tilt down stops capture to a temp WAV (always deleted in `finally`), transcribes via `POST /v1/voice/transcribe`, and streams the reply via `POST /v1/converse` (`mode: "voice"`, `client.kind: "even"`)
- live status cards show `Transcribing...`, `Waiting for hub...`, `Warming model...`, `Checking <source>...`, or `Thinking...`
- hub sentences are paginated for the G1 via `GlassesAnswerPaginator`: concise answers show on one full-width `0x4E` screen; multi-page answers open on the tap-enabled `0x4E` surface where right single tap (`F5 01` R) advances and left single tap (`F5 01` L) goes back
- spoken WAV playback plays each sentence's `speak` text sequentially on the phone speaker/earbuds when enabled in Settings
- follow-up turns reuse the hub's `session_id` while Chat mode stays active (and for 4 minutes in Glance Quick Ask)
- `F5 00` (double tap) cancels an in-flight turn (`POST /v1/converse/cancel`) and stops audio playback immediately, or closes the visible reply while keeping the session open
- leaving Chat mode resets and forgets the hub session (`DELETE /v1/sessions/{id}`)

### Phone Office Assistant (`AssistantPage`)

- accessible from the Home screen's **Office Assistant** card (works with or without glasses)
- supports typed questions (`mode: "text"`, unlocking 10-item lists and consequential Home Assistant scripts) and phone push-to-talk (`mode: "voice"`, writing temp WAVs only under `cache/assistant-temp/`, never `Recordings/Even Companion/`)
- displays hub grounding, source provenance/ages, full screen-only `detail` payloads (such as T3 agent messages), Stop/Cancel control, WAV replay, and optional glasses mirroring

### Configuration

- default hub URL: `https://deepthought.tail082c0b.ts.net:9448` (overridable in `Settings > Office Companion Hub` or `--dart-define="OFFICE_HUB_BASE_URL=..."`)
- authentication uses Tailscale Serve device authorisation (`GET /v1/whoami`); no API key or bearer token is configured or sent
- supported voices are fetched dynamically from `GET /v1/voice/voices` (currently `Samantha`); spoken replies are controlled by a global **Spoken responses** toggle (**off by default** — text only on glasses and phone) on the Home screen, Office Assistant bar, and Settings

### Failure handling

Short on-glasses failure messages (never auto-retried, no hidden fallback to DeepThought speech):
- no speech / empty transcript: `Didn't catch that`
- Mac speech busy (`429`): `Mac speech busy / Try again shortly`
- Hub busy (`429`): `Hub busy / Try again shortly`
- Mac speech offline (`503 speech_unavailable`): `Mac speech offline`
- Hub model offline (`503 brain_unavailable`): `Hub model offline`
- Unauthorised (`401`/`403`): `Device not authorised / Check hub settings`
- Hub unreachable: `Office hub unreachable`
- Timeout: `Speech timed out` / `Hub timed out`
- Cancelled: `Cancelled`

## Quick mode switching

Quick mode switching is now part of normal companion behaviour.

### Notification switching

- the persistent Android foreground notification shows the 3 modes that are not currently active
- the action order is stable using the global mode order:
  - `Glance`
  - `Navigate`
  - `Chat`
  - `Capture`
- tapping one switches mode immediately
- the mode changes without opening the full app UI
- the notification title updates to the new mode
- tapping the notification body opens the main app screen

### App and glasses behaviour

- app UI mode buttons switch mode immediately through the same central controller path as notification actions
- double tap still closes the current feature when something is active on the glasses
- if the glasses display is idle, double tap is now a no-op
- right-hold (`R21`) is consumed entirely by the QuickNote pipeline — it is
  not available as a mode-switch trigger (see QuickNote section below)

### Passive switching rules

Quick mode switches are passive:
- they do not auto-start Capture recording
- they do not auto-start Chat listening
- they do not auto-open a live Navigate instruction card
- they do not force a Glance notification render

Leaving a mode through quick switching follows the same cleanup rules as normal mode changes, including Chat session reset.

### Double-tap mode switch

- the companion app subscribes to `F5 20` and treats it as "double-tap fired,
  cycle to the next mode"
- mode order: `Glance` → `Navigate` → `Chat` → `Capture` → `Glance`
  (reusing the `AppMode.nextMode` cycle the right-hold POC uses)
- repeated triggers debounced at `1500ms`
- no idle-only gate is needed: when a feature is already active, the firmware
  emits `F5 00` (close-active) instead of `F5 20`, and that path is the
  existing close-active handling
- **blocked during active Capture recording:** `handleDoubleTapModeSwitch`
  refuses the gesture while a recording is in progress, preventing an
  accidental mode change from stopping or discarding an active recording
- this depends on the user setting the official Even Realities app's
  double-tap action to any **host-handled** feature. Verified configurations:
  - **Transcribe** ✓ — `F5 20` fires, mode cycle works
  - **Translate** ✓ — `F5 20` fires, mode cycle works
  - **Teleprompter** ✓ — `F5 20` fires, mode cycle works
  - **Dashboard** ✗ — firmware-native, `F5 20` does not fire (the dashboard
    still opens on-glasses, even with the official app force-stopped)
  - **None / Close active feature** ✗ — only `F5 00` fires (and only when
    something is open to close)
  - the setting is persisted on the glasses themselves, so it survives the
    official app being uninstalled, but if the user picks Dashboard or None
    the cycle will stop working
- the on-glasses overlay for the configured action (e.g. Transcribe's
  listening prompt) appears briefly alongside the mode switch — there is no
  way for the companion app to suppress it
- the firmware emits `F5 20` 1–6 s after the physical tap, so the mode change
  has a noticeable latency
- when this is removed or replaced, the wired up F5 20 case in
  [`lib/ble_manager.dart`](../lib/ble_manager.dart)
  should be cleaned up alongside the `handleDoubleTapModeSwitch` method in
  [`lib/services/companion_controller.dart`](../lib/services/companion_controller.dart)

## Mode-entry title cards and reconnect behaviour

### Mode-entry title cards

On entering Glance or Navigate mode (via double-tap, notification action, or app UI), the glasses
briefly flash the mode name before auto-clearing.

| Mode | Title text | Duration | Condition |
|---|---|---|---|
| Glance | `Glance` | ~500 ms | Always |
| Navigate | `Navigate` | ~500 ms | Only when no nav instruction is currently held |

The title card is rendered via `Proto.showTitleCard` (the `0x4E` text path), then auto-cleared
with `0x50 + 0x18` after the duration elapses. There is no persistence — the glasses return to
blank after the clear.

**Navigate hard constraint:** when a nav instruction is already in hand, the Navigate title card
is suppressed entirely. The clear sequence that ends a title card would cancel the nav session
boot if it landed mid-sequence. See "Card lifecycle" in the Navigate section above, and
`current-architecture.md` § "Transport health and recovery" for the `CompanionController` design.

Chat does not receive a title card in this version. Capture shows its idle
HUD (`Capture ready / Tilt up to record`) on mode entry rather than a
one-shot title card.

### Reconnected force-clear

On transport recovery after a real disconnect, the app:

1. Flashes "Reconnected" on the glasses for ~1 s (via `Proto.showTitleCard`).
2. Force-clears the display with `0x50 + 0x18`.
3. Conditionally resumes content in this priority order:
   - **Recording HUD** — if a Capture recording is active.
   - **Nav card** - while a nav card is live, steps 1-2 are skipped and the card is re-booted instead (see "Reconnect behaviour" under Navigate mode).
   - **Call HUD** — if a phone call is active.
   - **Blank** — otherwise; no content is sent.

The first connect of each app session is excluded — the "Reconnected" flash only fires on
reconnects after a real disconnect, not on the initial pairing at startup.

**Rationale:** after a partial or full disconnect the glasses can be left with stuck or stale
content on one or both lenses. The reconnect event is the natural moment to force-clear. The
previous behaviour — resending the last visible text via `TextService.resendLastText` and
`FeaturesServices.resendLastBmpData` — has been removed; replaying stale Glance content on
reconnect was the wrong policy.

See `current-architecture.md` § "Transport health and recovery — Reconnect display recovery"
for the implementation detail.

## Logging

Current logging posture:
- all Flutter-side logs route through a single `AppLog` helper
- operational lifecycle (`AppLog.info`) and error (`AppLog.error`) logs remain enabled
- verbose investigation logs (`AppLog.debug`) are disabled by default
- every log line carries a category tag prefix (e.g. `[BLE]`, `[Glance]`, `[Chat]`) for easy filtering

To re-enable verbose Flutter-side logging:

```powershell
flutter run --dart-define="COMPANION_VERBOSE_LOGS=true"
```

When verbose is enabled, the per-event BLE packet trace, F5/R21/RightHold probes, Glance/Navigate render diagnostics, tilt-intent traces, and dashboard/legacy traces all come back on.

To re-enable native Google Maps payload dumps:

```powershell
adb shell setprop log.tag.MapsNotificationDump DEBUG
adb logcat -s MapsNotificationDump
```

This keeps normal daily-use builds quieter while preserving a path for targeted investigation.

Tilt-intent debug logging:
- the controller emits narrow debug-level `TiltIntent` logs for pending, confirmed, cancelled, and cleanup cases around the `500ms` gate

Filtering by tag in `logcat` (examples):

```powershell
adb logcat | findstr "\[BLE\]"
adb logcat | findstr "\[Glance\] \[GlanceAssistant\]"
adb logcat | findstr "\[R21Probe\] \[RightHoldProbe\] \[QuickNoteProbe\]"
```

## Connection and transport reliability

Current runtime behaviour:
- left and right legs are monitored separately
- heartbeat success is tracked per leg
- repeated heartbeat/request failures can mark one leg degraded without declaring the whole session dead
- degraded legs can trigger bounded reconnect attempts
- **single-leg disconnects now trigger automatic reconnect:** if one leg drops while the other
  stays up, the app detects this and attempts to restore the dropped leg without any manual
  action or full-session teardown. Previously, only a full both-legs-down disconnect triggered
  automatic recovery for a single-leg drop.
- when transport recovers after a real disconnect (not the first connect of a session), the app
  flashes "Reconnected" for ~1 s, force-clears the display via `0x50 + 0x18`, then conditionally
  resumes content — see "Mode-entry title cards and reconnect behaviour" below

Practical effect:
- one eye can remain usable while the other is recovering
- single-leg drops auto-recover without requiring a manual `Force Reconnect`
- on full-session reconnect, a force-clear ensures stale content from either lens is wiped before
  content is conditionally restored
- a restart/reconnect should no longer be the only way to recover from every partial transport problem

## Auto-reconnection

The app reconnects automatically in two scenarios: after an unexpected full disconnect, and on app launch when a previously-paired device is known.

### Post-disconnect auto-reconnect

When the glasses disconnect unexpectedly, the app attempts reconnect using exponential backoff:

| Attempt | Delay before attempt |
|---|---|
| 1 | Immediate (0 s) |
| 2 | 30 s |
| 3 | 60 s |
| 4 | 120 s |

After four attempts without success, the app gives up and waits for a manual `Force Reconnect`.

With the native reconnect path now using `autoConnect=true`, devices coming back into range after a drop (glasses removed and replaced, briefly pocketed, emerging from sleep) should reconnect silently within approximately 10 seconds without any manual intervention.

During active reconnect attempts, the connection status shown in the app is `Reconnecting...`.

### Cradle-aware skip

Before starting auto-reconnect, the app checks the last known wear state (persisted in `AppSettingsStore`). If the glasses were last seen in cradle — `F5 08` or `F5 0B` — auto-reconnect is skipped entirely. The assumption is that the user deliberately put the glasses away, and retrying would be unwanted churn.

Auto-reconnect proceeds only when the last recorded wear state was worn (`F5 06`) or is not yet known (the app has never received a wear-state event from the current pairing).

The persisted wear state survives both disconnection and app restart, so the cradle-check works correctly even if the app is restarted while the glasses are in their case.

### Single-leg auto-reconnect

If one leg disconnects whilst the other remains connected (for example, the left temple briefly
goes out of range), the app detects this and attempts to restore the dropped leg automatically.
Up to 3 per-leg reconnect attempts are made. No full-session teardown is triggered, and no
manual `Force Reconnect` is needed.

The check is gated on the session having been fully connected at least once before (`wasConnected`),
which prevents false triggers during initial connection setup when the two legs connect a few
milliseconds apart.

When a leg drop is detected, per-service session flags (`_isListening`, `_isThinking`,
`_isRecording`) are reset synchronously before any reconnect attempt. This prevents stale
in-progress state from a mid-session drop from blocking self-clearing status messages (such as
"Mic start failed") on the recovered leg.

If Android's `autoConnect=true` reconnect path silently pends with no callback (a known Android
behaviour), a 30-second watchdog clears the in-flight flag so the health monitor can retry.

### App-launch auto-connect

On app launch, if a previously-paired device exists (channel number persisted in `AppSettingsStore.ble.last_channel_number`) AND the last recorded wear state is not `inCradle`, the app starts a BLE scan automatically and connects when the known glasses are found. No manual action is required.

If the last wear state was `inCradle`, the launch-time scan is suppressed — consistent with the cradle-aware skip above.

Once a successful connection is made (whether via auto-reconnect or app-launch auto-connect), the authoritative settings re-push applies as normal — see `current-architecture.md` § "Authoritative settings model".

## Home screen

Current behaviour:
- the connection area stays prominent at the top during startup, scanning, disconnected, or degraded states
- once both legs are healthy, that area compresses into a smaller status card
- the compact state still shows:
  - connection state
  - left/right compact status
  - current mode
  - health summary
  - glasses battery percentage when known
  - case (cradle) battery percentage when known
  - wear state: `Worn`, `In cradle`, or `—` if not yet known
  - last saved capture when present
- battery and wear state values are pushed by the glasses; once a value
  arrives the relevant pill appears, and the home card live-updates as the
  glasses re-push values
- on full disconnect, battery values clear and wear state returns to `—`
- a `Force Reconnect` action remains available in the connection area
- during auto-reconnect attempts the connection status shows `Reconnecting...`
- occasional setup items now live under `Settings` rather than staying on the main screen

### Display section

When the glasses are connected, a `Display` card appears between the Modes
card and the Chat Log on the home screen. It contains:

- a brightness slider with the underlying firmware range 0–42; dragging the
  slider does not send anything in flight, the value is committed on release.
  The slider is disabled while auto brightness is on and keeps its value
- an `Auto brightness` switch. Turning it on sends level 0 with auto on,
  because the firmware treats the level as a floor and never auto-dims below
  it ([FINDINGS-battery+brightness.md](FINDINGS-battery+brightness.md)).
  Turning it off sends the slider value with auto off. The reconnect push
  applies the same rule (`Proto.brightnessPayload`)
- a small `Confirmed: N` label that reflects the most recent
  `F5 12 <level>` echo from the firmware so the user can see the difference
  between requested and actually applied brightness when auto brightness is
  doing its own thing

The auto flag is locally tracked from the last sent command because the
firmware does not echo it back. On full disconnect, the displayed slider
position and auto flag reset to defaults in the UI. On the next connect, the
persisted values are re-pushed to the firmware as part of the authoritative
settings reconcile (see `current-architecture.md` — "Authoritative settings
model").

## Background behaviour

The app is intended to keep functioning as a permanent companion app, not only while visible on screen.

Current foundation:
- Android foreground service
- persistent Android notification
- notification listener remains active
- mode state is reflected in the ongoing system notification

This is implemented narrowly, but it is already part of the current app shape.

## Validation workflow

Known-good local validation commands:

```powershell
flutter analyze
flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

Practical rule:
- `flutter run` is not enough as final validation
- the app must also be checked from an installed release APK on the target phone

## Notification ingestion

Current behaviour:
- the app captures recent Android notifications
- recent notifications are cached natively
- Flutter hydrates from that feed and also receives pushed notification events
- phone-side dismissal by notification key is supported on a best-effort basis

This supports:
- Glance mode
- Navigate mode

## Current known problems / open edges

- Glance left/right synchronisation still needs watching under rapid notification arrival
- some notification sources/messages still need smarter formatting
- Capture mode stop/save semantics and recordings-list behaviour need continued real-world validation
- Navigate: walking navigator needs longer live walks; the Google Maps fallback path needs a device test after its rewrite
- Chat / Office Assistant: migrated to the shared Office Companion hub with paginated `0x4E` replies and optional Mac WAV playback (device-confirmed 2026-11-25); continue observing edge-case busy/offline recovery and multi-turn follow-ups in daily use
