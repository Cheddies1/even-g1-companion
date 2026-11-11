# Brief for Codex: t3-relay on deepthought

Status: approved by Eddie and sent to Codex (codex_home) 2026-11-11.
Context: [t3-notifications.md](t3-notifications.md).

## Ask

Build a small read-only service on deepthought, `t3-relay` (rename if you
prefer), that watches T3 Code threads and tells the Even companion app on
Eddie's phone when a thread needs him. Shape it like cartographer: systemd user
unit, loopback listener, Tailscale Serve tailnet-only HTTPS on a free port
(9447 if free), no Funnel, no application authentication, a runbook in the
deepthought repo under a new component folder, and an entry in the box README.

## Why a relay

T3 is v0.1.6 with frequent schema migrations and no published client API. The
phone must not depend on T3's internals; the relay is the one place that
changes when T3 does. How the relay reads T3 is your call: T3's agent-facing
MCP surface, its client WebSocket with a paired credential, or read-only access
to its state store. Pick whichever survives T3 upgrades best, and say which and
why in the runbook. The relay must never write to T3.

## Rules (relay-owned; the phone applies none)

Per thread, from T3's `status`, open pending requests, `settled`, `snoozed` and `parentThreadId`:

- `waiting`: the thread has any open pending request (tool approval, a question,
  a secret prompt; T3's UI shows these as "Input"), or status `waiting`. T3
  tracks pending requests separately from thread status, so do not rely on
  status alone: check whether a secret prompt leaves status at `running` and
  record the answer in the runbook. Raise at once; the summary is the request's
  own title (for example "CloudFlow device API token for CFEJT005 (FAT)").
- `your_turn`: status `completed` and not settled. Raise once per run.
- `failed`: status `failed` or `interrupted`. Raise once per run.
- Clear when the thread is settled, snoozed, starts a new run, or leaves those
  states. A `waiting` item clears when its pending request is answered or
  declined; if the run then continues, nothing is raised until it next
  stops.
- Ignore subagent threads (`parentThreadId` set) and snoozed threads.
- A server restart of either T3 or the relay must not re-raise items the phone
  already has; it may re-send them as part of a snapshot.

## Contract to implement (adjust if you have a better shape, then document it)

`GET /v1/attention` returns the current attention set and a cursor:

```json
{"cursor":"1042","items":[{"thread_id":"...","run_id":"...","state":"waiting","project":"EvenDemoApp","title":"Review PR 7550","since":"2026-11-11T08:46:56Z","summary":"Needs approval: post a comment on PR 7550"}]}
```

- `summary`: at most 160 characters, plain text, from the latest agent message
  or the pending approval/question. No secrets, tokens or file contents beyond
  that line.
- `project`: the project's display name, not its id.

`GET /v1/events?after=<cursor>`: server-sent events. Each event is
`{"seq":"1043","type":"raised"|"updated"|"cleared","item":{...}}` with the same
item shape (`cleared` needs only `thread_id`). Replay everything after the
cursor, then stream live. A comment heartbeat at least every 25 s. A cursor too
old to replay returns HTTP 410; the phone then fetches `/v1/attention` again.

`GET /v1/health` for monitoring.

## Done when

- `curl` from a tailnet client shows the attention set and a live `raised` and
  `cleared` event for a real thread transition (finish a run, then settle it).
- A T3 restart and a relay restart each leave the attention set correct and
  produce no duplicate `raised` events.
- Runbook, box README row and Serve mapping documented; contract written for
  the app repo as `docs/t3-relay-contract.md` (EvenDemoApp), in the style of
  `docs/cartographer-contract.md`.

## Not in scope

Push to anything other than this stream (no ntfy, no FCM). Write actions
(settle, snooze, reply). Any change to T3 itself or its Serve route.
