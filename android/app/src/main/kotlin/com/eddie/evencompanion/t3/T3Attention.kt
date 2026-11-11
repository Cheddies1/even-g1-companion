package com.eddie.evencompanion.t3

import org.json.JSONArray
import org.json.JSONObject

/**
 * Pure core of the T3 thread notifications (docs/plans/t3-notifications.md).
 * No Android types, so the JVM unit tests cover it.
 *
 * The relay (`t3-relay` on deepthought, contract in docs/t3-relay-contract.md)
 * owns every rule about which threads need Eddie. The phone only mirrors the
 * relay's attention set into notifications: post on raise, cancel on clear.
 */
data class AttentionItem(
    val threadId: String,
    val runId: String,
    /** `waiting`, `your_turn` or `failed`; anything else is shown as-is. */
    val state: String,
    val project: String,
    val title: String,
    val since: String,
    val summary: String,
) {
    /** Same state for the same run: re-sending it must not alert again. */
    fun sameAlertAs(other: AttentionItem) = state == other.state && runId == other.runId

    val stateLabel: String
        get() = when (state) {
            "waiting" -> "Needs input"
            "your_turn" -> "Your turn"
            "failed" -> "Failed"
            else -> state.replace('_', ' ').replaceFirstChar { it.uppercase() }
        }

    val isUrgent: Boolean get() = state == "waiting"

    fun toJson(): JSONObject = JSONObject()
        .put("thread_id", threadId)
        .put("run_id", runId)
        .put("state", state)
        .put("project", project)
        .put("title", title)
        .put("since", since)
        .put("summary", summary)

    companion object {
        /** Null when the object has no thread id; every other field degrades to a default. */
        fun fromJson(o: JSONObject?): AttentionItem? {
            if (o == null) return null
            val threadId = o.optStringOrNull("thread_id") ?: return null
            return AttentionItem(
                threadId = threadId,
                runId = o.optStringOrNull("run_id") ?: "",
                state = o.optStringOrNull("state") ?: "your_turn",
                project = o.optStringOrNull("project") ?: "",
                title = o.optStringOrNull("title") ?: "T3 thread",
                since = o.optStringOrNull("since") ?: "",
                summary = o.optStringOrNull("summary") ?: "",
            )
        }
    }
}

data class AttentionSnapshot(val cursor: String?, val items: List<AttentionItem>)

sealed class RelayEvent {
    abstract val seq: String?

    data class Raised(override val seq: String?, val item: AttentionItem) : RelayEvent()
    data class Cleared(override val seq: String?, val threadId: String) : RelayEvent()
    /** Parsed but not understood (a newer relay); the cursor still advances past it. */
    data class Unknown(override val seq: String?, val type: String) : RelayEvent()
}

object RelayJson {
    fun parseSnapshot(body: String): AttentionSnapshot {
        val o = JSONObject(body)
        val arr = o.optJSONArray("items") ?: JSONArray()
        val items = (0 until arr.length()).mapNotNull { AttentionItem.fromJson(arr.optJSONObject(it)) }
        return AttentionSnapshot(o.optStringOrNull("cursor"), items)
    }

    /** [sseId] is the SSE `id:` field, used when the JSON carries no `seq`. */
    fun parseEvent(data: String, sseId: String? = null): RelayEvent? {
        val o = runCatching { JSONObject(data) }.getOrNull() ?: return null
        val seq = o.optStringOrNull("seq") ?: sseId
        val type = o.optStringOrNull("type") ?: return null
        val itemJson = o.optJSONObject("item")
        return when (type) {
            "raised", "updated" -> AttentionItem.fromJson(itemJson)?.let { RelayEvent.Raised(seq, it) }
            "cleared" -> {
                val id = itemJson?.optStringOrNull("thread_id") ?: o.optStringOrNull("thread_id")
                id?.let { RelayEvent.Cleared(seq, it) }
            }
            else -> RelayEvent.Unknown(seq, type)
        }
    }
}

/**
 * Server-sent events framing (WHATWG). Feed it lines without their terminator;
 * it returns a complete message on each blank line. Comment lines (`:`) are
 * heartbeats and only refresh liveness.
 */
class SseLineParser {
    data class Message(val id: String?, val event: String?, val data: String)

    private var id: String? = null
    private var event: String? = null
    private val data = StringBuilder()
    private var hasData = false

    fun feed(line: String): Message? {
        if (line.isEmpty()) {
            val msg = if (hasData) Message(id, event, data.toString()) else null
            event = null
            data.setLength(0)
            hasData = false
            return msg
        }
        if (line.startsWith(":")) return null
        val colon = line.indexOf(':')
        val field = if (colon < 0) line else line.substring(0, colon)
        var value = if (colon < 0) "" else line.substring(colon + 1)
        if (value.startsWith(" ")) value = value.substring(1)
        when (field) {
            "data" -> {
                if (hasData) data.append('\n')
                data.append(value)
                hasData = true
            }
            "id" -> id = value
            "event" -> event = value
        }
        return null
    }
}

/**
 * The phone's mirror of the relay's attention set, and the notification
 * actions needed to keep the shade in step with it.
 */
class AttentionBook(initial: Collection<AttentionItem> = emptyList()) {
    sealed class Action {
        /** [alert] false: update in place without sound or vibration. */
        data class Post(val item: AttentionItem, val alert: Boolean) : Action()
        data class Cancel(val threadId: String) : Action()
    }

    private val items = LinkedHashMap<String, AttentionItem>().apply {
        initial.forEach { put(it.threadId, it) }
    }

    val size: Int get() = items.size
    fun all(): List<AttentionItem> = items.values.toList()

    fun applySnapshot(snapshot: Collection<AttentionItem>): List<Action> {
        val incoming = snapshot.associateBy { it.threadId }
        val actions = mutableListOf<Action>()
        items.keys.filter { it !in incoming }.forEach {
            items.remove(it)
            actions += Action.Cancel(it)
        }
        snapshot.forEach { upsert(it)?.let(actions::add) }
        return actions
    }

    fun apply(event: RelayEvent): List<Action> = when (event) {
        is RelayEvent.Raised -> listOfNotNull(upsert(event.item))
        is RelayEvent.Cleared ->
            if (items.remove(event.threadId) != null) listOf(Action.Cancel(event.threadId)) else emptyList()
        is RelayEvent.Unknown -> emptyList()
    }

    fun clear(): List<Action> {
        val actions = items.keys.map { Action.Cancel(it) }
        items.clear()
        return actions
    }

    private fun upsert(item: AttentionItem): Action? {
        val old = items[item.threadId]
        items[item.threadId] = item
        return when {
            old == null || !old.sameAlertAs(item) -> Action.Post(item, alert = true)
            old != item -> Action.Post(item, alert = false)
            else -> null
        }
    }

    fun toJson(): String = JSONArray().apply { items.values.forEach { put(it.toJson()) } }.toString()

    companion object {
        fun fromJson(s: String?): AttentionBook {
            if (s.isNullOrBlank()) return AttentionBook()
            val arr = runCatching { JSONArray(s) }.getOrNull() ?: return AttentionBook()
            return AttentionBook((0 until arr.length()).mapNotNull { AttentionItem.fromJson(arr.optJSONObject(it)) })
        }
    }
}

private fun JSONObject.optStringOrNull(key: String): String? =
    if (!has(key) || isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
