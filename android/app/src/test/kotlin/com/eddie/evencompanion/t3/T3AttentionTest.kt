package com.eddie.evencompanion.t3

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class T3AttentionTest {
    private fun item(id: String, state: String = "your_turn", run: String = "r1", summary: String = "done") =
        AttentionItem(id, run, state, "EvenDemoApp", "Title $id", "2026-11-11T09:00:00Z", summary)

    @Test
    fun parsesSnapshotAndSkipsItemsWithoutThreadId() {
        val snap = RelayJson.parseSnapshot(
            """{"cursor":"1042","items":[
              {"thread_id":"a","run_id":"r1","state":"waiting","project":"xburst","title":"Review PR","since":"2026-11-11T08:46:56Z","summary":"Needs approval"},
              {"run_id":"r2","state":"failed"}]}""",
        )
        assertEquals("1042", snap.cursor)
        assertEquals(1, snap.items.size)
        assertEquals("waiting", snap.items[0].state)
        assertEquals("Needs input", snap.items[0].stateLabel)
        assertTrue(snap.items[0].isUrgent)
    }

    @Test
    fun parsesRaisedClearedAndUnknownEvents() {
        val raised = RelayJson.parseEvent("""{"seq":"7","type":"raised","item":{"thread_id":"a","state":"your_turn"}}""")
        assertEquals(RelayEvent.Raised("7", AttentionItem("a", "", "your_turn", "", "T3 thread", "", "")), raised)
        val updated = RelayJson.parseEvent("""{"seq":"8","type":"updated","item":{"thread_id":"a","state":"waiting"}}""")
        assertTrue(updated is RelayEvent.Raised)
        assertEquals(RelayEvent.Cleared("9", "a"), RelayJson.parseEvent("""{"seq":"9","type":"cleared","item":{"thread_id":"a"}}"""))
        assertEquals(RelayEvent.Unknown("10", "renamed"), RelayJson.parseEvent("""{"seq":"10","type":"renamed"}"""))
        assertNull(RelayJson.parseEvent("not json"))
    }

    @Test
    fun eventFallsBackToSseIdForCursor() {
        val e = RelayJson.parseEvent("""{"type":"cleared","thread_id":"a"}""", sseId = "55")
        assertEquals(RelayEvent.Cleared("55", "a"), e)
    }

    @Test
    fun sseParserJoinsDataLinesAndIgnoresHeartbeats() {
        val p = SseLineParser()
        assertNull(p.feed(": keepalive"))
        assertNull(p.feed(""))
        assertNull(p.feed("id: 12"))
        assertNull(p.feed("event: attention"))
        assertNull(p.feed("data: {\"a\":"))
        assertNull(p.feed("data:1}"))
        assertEquals(SseLineParser.Message("12", "attention", "{\"a\":\n1}"), p.feed(""))
        // id persists across messages, event does not
        assertNull(p.feed("data: x"))
        assertEquals(SseLineParser.Message("12", null, "x"), p.feed(""))
    }

    @Test
    fun raiseAlertsOnceAndUpdatesSilently() {
        val book = AttentionBook()
        assertEquals(listOf(AttentionBook.Action.Post(item("a"), true)), book.apply(RelayEvent.Raised("1", item("a"))))
        // identical re-send: nothing
        assertEquals(emptyList<AttentionBook.Action>(), book.apply(RelayEvent.Raised("2", item("a"))))
        // same state and run, new summary: silent update
        val newer = item("a", summary = "more")
        assertEquals(listOf(AttentionBook.Action.Post(newer, false)), book.apply(RelayEvent.Raised("3", newer)))
        // state change on the same run: alert again
        val waiting = item("a", state = "waiting")
        assertEquals(listOf(AttentionBook.Action.Post(waiting, true)), book.apply(RelayEvent.Raised("4", waiting)))
        // new run, same state: alert again
        val nextRun = item("a", state = "waiting", run = "r2")
        assertEquals(listOf(AttentionBook.Action.Post(nextRun, true)), book.apply(RelayEvent.Raised("5", nextRun)))
    }

    @Test
    fun clearCancelsOnlyKnownThreads() {
        val book = AttentionBook(listOf(item("a")))
        assertEquals(listOf(AttentionBook.Action.Cancel("a")), book.apply(RelayEvent.Cleared("1", "a")))
        assertEquals(emptyList<AttentionBook.Action>(), book.apply(RelayEvent.Cleared("2", "a")))
        assertEquals(0, book.size)
    }

    @Test
    fun snapshotAfterRestartDoesNotRealertButCancelsGoneThreads() {
        val persisted = AttentionBook(listOf(item("a"), item("b"))).toJson()
        val book = AttentionBook.fromJson(persisted)
        val actions = book.applySnapshot(listOf(item("a"), item("c")))
        assertEquals(
            listOf(AttentionBook.Action.Cancel("b"), AttentionBook.Action.Post(item("c"), true)),
            actions,
        )
        assertEquals(setOf("a", "c"), book.all().map { it.threadId }.toSet())
    }

    @Test
    fun corruptPersistedBookStartsEmpty() {
        assertEquals(0, AttentionBook.fromJson("{oops").size)
        assertEquals(0, AttentionBook.fromJson(null).size)
    }
}
