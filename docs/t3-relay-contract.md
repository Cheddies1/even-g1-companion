# T3 relay HTTP contract v1

Running on deepthought, service `1.0.0`, 2026-11-11. Base URL: `https://deepthought.tail082c0b.ts.net:9447`. HTTPS is Tailscale Serve, tailnet only, with no application authentication. No Funnel or LAN listener. The API binds `127.0.0.1:8767`. Operational runbook: [deepthought t3-relay](../../deepthought/t3-relay/README.md). Implementation: [t3-relay](../../t3-relay/README.md).

## Snapshot

`GET /v1/attention` returns HTTP 200, UTF-8 JSON, `Cache-Control: no-store`. Snapshot and cursor are atomic. Treat IDs and decimal cursor strings as opaque strings. Items are ordered by thread ID; order has no attention significance.

```json
{"cursor":"1042","items":[{"thread_id":"thread-id","run_id":"run-id","state":"waiting","project":"EvenDemoApp","title":"Review PR 7550","since":"2026-11-11T08:46:56.000Z","summary":"CloudFlow device API token for CFEJT005 (FAT)"}]}
```

Every item has exactly these fields. `thread_id` and `run_id` are T3 identifiers. `state` is `waiting`, `your_turn` or `failed`. `project` is the project display name. `title` is the thread title rendered as plain text. `since` is a UTC ISO-8601 timestamp for the request opening or run completion, with fractional seconds where available; it stays stable while the same attention episode remains active. `summary` is plain text, at most 160 Unicode characters. Waiting uses the selected request's own title or label, then its first question or approval prompt when T3 has no title. Your-turn and failed use the latest assistant message in that run, excluding reasoning. Empty summary is valid when no assistant message exists. Fenced code and link destinations are removed. Whitespace is collapsed. The relay never reads secret values or attachment/file contents.

The relay owns all selection rules. An open runtime request or pending secret/input card raises `waiting` even when the run stays `running`; status `waiting` also qualifies. Completed, unsettled runs raise `your_turn`. Failed or interrupted runs raise `failed`. Settled, snoozed, archived, deleted and child threads are absent. Answering a request, settling, snoozing or starting another run clears the prior attention item. A waiting-to-completed transition emits a clear followed by a raise for your-turn. With multiple pending requests the most recently opened request supplies the summary. The phone applies no T3 state rules.

## Resumable events

Fetch the snapshot, apply its full item set, persist its cursor, then open `GET /v1/events?after=1042`. The stream replays retained events strictly after the cursor and continues live. No event is lost between snapshot and stream connection. HTTP 200 has `Content-Type: text/event-stream; charset=utf-8` and `Cache-Control: no-cache, no-transform`. Each event has an SSE `id` equal to JSON `seq`; it has no SSE `event` field, so it is a standard message event.

```text
: heartbeat

id: 1043
data: {"seq":"1043","type":"raised","item":{"thread_id":"thread-id","run_id":"run-id","state":"your_turn","project":"EvenDemoApp","title":"Review PR 7550","since":"2026-11-11T08:48:00.000Z","summary":"Review complete."}}

id: 1044
data: {"seq":"1044","type":"updated","item":{"thread_id":"thread-id","run_id":"run-id","state":"your_turn","project":"EvenDemoApp","title":"Review complete","since":"2026-11-11T08:48:00.000Z","summary":"Review complete."}}

id: 1045
data: {"seq":"1045","type":"cleared","item":{"thread_id":"thread-id"}}

```

`raised` and `updated` carry full items and both upsert the phone's item by `thread_id`. `cleared` carries only `thread_id` and removes that item. Apply each event and persist its `seq` together. Ignore already-applied sequence numbers. `updated` changes an existing item or restores a previously observed episode without raising it again. A new run gets a separate raise. Multiple request changes within the same waiting state update the item in place. A restart can replay events if the client supplied an earlier cursor; it does not generate another `raised` for an already observed episode.

Heartbeat is an SSE comment `: heartbeat` followed by a blank line, sent immediately on connection and every 20 seconds. It has no JSON, sequence or cursor effect. Do not create a notification from comments. Stream reads can wait indefinitely. Use a read timeout longer than 25 seconds and reconnect with backoff after EOF, timeouts or network errors. `Last-Event-ID` is accepted when `after` is absent; `after` takes precedence. One cursor is required.

The latest 10,000 events are retained across process restarts. A cursor below the replay floor or ahead of the current cursor returns HTTP 410 before opening SSE, with exactly `{"error":"cursor_expired"}`. Fetch `/v1/attention`, replace the full phone set, store its cursor and reconnect. An existing stream overtaken by retention closes; its next connection receives 410. Cursors expire by event count, not time.

## Health and failures

`GET /v1/health` returns HTTP 200 when the latest source read succeeded, otherwise HTTP 503. Shape:

```json
{"service":"t3-relay","version":"1.0.0","ready":true,"last_success":"2026-11-11T09:23:46.366Z"}
```

`last_success` is null until the first successful poll. The adapter reads T3 every second, so attention latency is normally under a second plus network delay. Transitions entirely between polls are not emitted. Relay state and events commit atomically to its own SQLite store. Source errors preserve that store, return HTTP 503 `{"error":"source_unavailable"}` from snapshot/new streams and close existing streams. The phone retains its current set and retries; it must not infer clears from an error. A T3 restart alone does not reset relay cursors or episode identities.

| HTTP | JSON error / meaning |
|---|---|
| 400 | `{"error":"invalid_cursor"}`: absent, empty, repeated, non-decimal, negative or more than 19 digit cursor |
| 404 | `{"error":"not_found"}`: unknown path |
| 410 | `{"error":"cursor_expired"}`: snapshot required |
| 503 | `{"error":"source_unavailable"}`: source read/schema failure; retain phone state and retry |

No write endpoints or write credentials exist. `/v1` fixes these response and event shapes; clients should ignore future additive fields. Breaking changes require `/v2`.
