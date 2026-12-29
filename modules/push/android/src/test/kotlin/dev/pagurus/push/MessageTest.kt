package dev.pagurus.push

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MessageTest {
    private fun parse(text: String) = Message.parse(text, "My game")

    @Test fun declarative() {
        val m = parse("""{"web_push":8030,"notification":{"title":"Your turn","body":"Bob played","tag":"game-7","navigate":"https://game.example.com/7","silent":true,"renotify":true,"timestamp":5,"data":{"game":7}}}""")
        assertEquals(listOf("Your turn", "Bob played", "game-7", "https://game.example.com/7", true, true, 5L), listOf(m.title, m.body, m.tag, m.navigate, m.silent, m.renotify, m.timestamp))
        assertEquals(7, (m.data as JSONObject).getInt("game"))
    }

    @Test fun older() {
        val m = parse("""{"title":"T","options":{"body":"B","data":{"navigate":"/x"}}}""")
        assertEquals(listOf("T", "B", "/x"), listOf(m.title, m.body, m.navigate))
        assertEquals("N", parse("""{"notification":{"title":"N"}}""").title)
    }

    @Test fun anythingElse() {
        assertEquals("My game" to "hello", parse("hello").let { it.title to it.body })
        assertEquals("My game" to null, parse("").let { it.title to it.body })
        assertEquals("My game" to "[1]", parse("[1]").let { it.title to it.body })
        val odd = parse("""{"notification":{"title":{"a":1},"body":7,"tag":[],"navigate":{},"silent":"yes","timestamp":"x","data":null}}""")
        assertEquals("My game", odd.title)
        listOf(odd.body, odd.tag, odd.navigate, odd.data, odd.timestamp).forEach { assertNull(it) }
        assertEquals(false, odd.silent)
    }

    @Test fun untrustedText() {
        val m = parse(JSONObject().put("title", "a\u202Eb\u0000c\u2066 ".repeat(200)).put("body", "one\ntwo").toString())
        assertTrue(m.title.length <= 200)
        assertTrue(m.title.none { it == '\u202E' || it == '\u0000' || it == '\u2066' })
        assertEquals("one\ntwo", m.body)
    }
}
