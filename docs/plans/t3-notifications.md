# Plan: T3 Code thread notifications

Status: phase 1 done, phase 2 built, phase 3 in progress (2026-11-11). Worklist item `t3-notifications`.

## Goal

Tell Eddie when a T3 Code thread on deepthought needs him, on the phone, the
watch and the glasses, with or without the glasses on. T3 has no notification
path of its own today: it is tailnet-only with no cloud relay, and the T3
Android app (`com.t3tools.t3code`) does not alert on blocked or finished
threads.

The companion app is the receiver. It already works without glasses (phone-mic
recording), so this is another glasses-optional feature.

Out of scope: a fifth "dev dashboard" mode with swipeable thread pages. Raised
and dropped on 2026-11-11 as a solution looking for a problem; revisit only if
notifications alone fall short.

## What needs Eddie

T3 already models this. `t3_thread_list` returns per thread: `status`
(`idle`, `preparing`, `queued`, `starting`, `running`, `waiting`, `completed`,
`interrupted`, `failed`, `cancelled`, `rolled_back`), `settled`, `snoozed`,
`parentThreadId` (subagents), `title`, `projectId` and `updatedAt`.

| State | Rule | Urgency |
|---|---|---|
| Waiting | an open pending request (approval, question or secret prompt; T3's UI labels it "Input") or `status = waiting`. Common for actions across external services. Pending requests are tracked apart from status, so the relay must check both | High: alert at once |
| Your turn | `status = completed` and not `settled`: the run finished and the next move is Eddie's. The main inbox | Default: alert once per run |
| Failed | `status` in `failed`, `interrupted` | Default: alert once per run |
| Cleared | the thread is settled, snoozed, starts a new run, or leaves the states above | Remove the notification |

Never alert for subagent threads (`parentThreadId` set) or snoozed threads.

## Shape

```
T3 server (deepthought) -> t3-relay (deepthought, Codex) -> companion app (phone) -> Android notification
                                                                                      |-> Glance on the glasses (notification relay)
                                                                                      |-> Galaxy Watch (native notification mirroring)
```

- **t3-relay** owns all of the logic above and hides T3's internals. T3 is
  v0.1.x with frequent schema migrations and no published client API; the
  phone must depend on a narrow contract we own, as with cartographer. Brief:
  [t3-relay-brief.md](t3-relay-brief.md). Contract, once built:
  [../t3-relay-contract.md](../t3-relay-contract.md).
- **Phone receiver** holds one long-lived event stream to the relay, catches up
  by cursor after any drop, and posts one notification per thread (tagged by
  thread id, updated in place, cancelled on clear). It is dumb: no state rules
  on the phone.

## Phone-side design points

- **Native Kotlin, not Dart.** The Flutter engine dies on swipe-from-recents and
  `CompanionForegroundService` then shows its stopped state and stops itself
  (see `companion-lifetime-decision`). A Dart receiver would go deaf. The
  receiver is a small Kotlin client with no engine dependency; posting
  notifications is native anyway.
- **Which service hosts it** (decide at build time). Option A: its own
  `specialUse` foreground service on a minimum-importance channel, so it
  outlives the engine; cost is a second ongoing notification. Option B: host it
  in `CompanionForegroundService` and stop that service stopping itself when
  the engine dies; this touches `companion-lifetime-decision` step 2, so do not
  take it without that design pass. Chosen: A (`t3/T3NotifyService`). Not `dataSync`: Android 15 caps that
  type at 6 hours a day.
- **Battery.** Confirmed 2026-11-11 over adb: the app is on the device-idle
  allowlist and `RUN_ANY_IN_BACKGROUND` is allowed, so the stream keeps network
  access in Doze. Samsung's optimiser and Tailscale dropping remain the field
  risks; cursor catch-up covers short gaps.
- **No new HTTP dependency.** Server-sent events over `HttpURLConnection` are
  enough.
- **Notification content.** Title: thread title. Text: state plus project, then
  the relay's short summary, shown on phone, watch and glasses alike (decided
  2026-11-11: it is Eddie's own phone; no hide setting). Waiting uses a high-importance channel; the rest
  default. Tap opens the T3 app (launch intent; a deep link into a specific
  thread is unverified).
- **Glasses.** The Kotlin listener passes the app's own notifications, but the
  Dart `NotificationPolicy` blocked the whole package. It now lets the
  `t3_waiting` and `t3_threads` channels through and keeps every other
  companion notification blocked.
- **Watch.** Galaxy Wearable mirrors phone notifications; the companion app's
  per-app toggle must be on. No watch app change.
- **Settings.** One toggle and the relay URL in Settings.

## Phases

1. **Relay (Codex).** Build `t3-relay` on deepthought to the brief; publish the
   contract as `docs/t3-relay-contract.md`. Done when a snapshot and a live
   event for a real thread transition are visible from the phone's tailnet
   address with `curl`.
2. **Phone receiver.** Kotlin client, the hosting service, notification
   channels, settings toggle. Unit-test the event parsing and per-thread
   notification bookkeeping on the JVM.
3. **Device verification.** Each state raises and clears; reconnect catch-up
   after `adb shell cmd bluetooth_manager disable` / Wi-Fi off / Tailscale off;
   overnight screen-off; swipe-from-recents; notification on the watch; Glance
   shows it on the glasses.

## Open questions

- Write actions (settle, snooze from the notification) need a writable relay.
  Read-only for v1.
- Quiet hours. Probably not needed for v1; Android's Do Not Disturb applies.
