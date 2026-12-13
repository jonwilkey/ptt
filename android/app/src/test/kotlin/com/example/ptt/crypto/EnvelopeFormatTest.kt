package com.example.ptt.crypto

import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Envelope formats 1 and 2 (docs/protocol.md section 7, ADR 0022): the page's kind. */
class EnvelopeFormatTest {
    private val pageId = "5f0c2a9e-3b1d-4c7a-9e21-6d8b0f4a7c13"
    private val sessionId = "a8d4e6b2-71c9-4f30-8b5e-2c9a1d7e3f60"
    private val fromDevice = "c3e9a7f1-5d2b-4b84-a6e0-9f1c8d3b2a57"
    private val toUser = "0b7e4c1d-9a2f-4e68-b3c5-71d0a9e2f845"
    private val recipient = "22222222-2222-4222-8222-222222222222"
    private val wrapped = ByteArray(EnvelopePayload.WRAPPED_KEY_BYTES) { it.toByte() }

    private fun payload(kind: PageKind = PageKind.TALK) = EnvelopePayload(
        pageId,
        sessionId,
        fromDevice,
        toUser,
        "normal",
        1_789_920_000_000L,
        mapOf(recipient to wrapped),
        kind
    )

    /** The format 1 payload exactly as the format-1-only encoder wrote it. */
    private val format1Text = """{"format":1,"page_id":"$pageId","session_id":"$sessionId",""" +
        """"from_device":"$fromDevice","to_user":"$toUser","level":"normal","created_at":1789920000000,""" +
        """"keys":{"$recipient":"${B64u.encode(wrapped)}"}}"""

    /** [format1Text] with `format` set to [format] (raw JSON) and [extra] members appended. */
    private fun text(format: String, extra: String = ""): ByteArray =
        (format1Text.replaceFirst("\"format\":1,", "\"format\":$format,").dropLast(1) + extra + "}")
            .toByteArray(Charsets.UTF_8)

    private fun kind(json: String) = ""","kind":$json"""

    private fun assertMalformed(what: String, bytes: ByteArray) {
        try {
            EnvelopePayload.parse(bytes)
            fail("$what: expected a ProtocolException")
        } catch (_: ProtocolException) {
            // expected
        }
    }

    @Test
    fun pageKindWireAndHandsOff() {
        assertEquals(listOf("talk", "call", "text"), PageKind.entries.map { it.wire })
        assertFalse(PageKind.TALK.handsOff)
        assertTrue(PageKind.CALL.handsOff)
        assertTrue(PageKind.TEXT.handsOff)
        PageKind.entries.forEach { assertEquals(it, PageKind.fromWire(it.wire)) }
        listOf("", "CALL", "Talk", "video", " call").forEach { assertNull(it, PageKind.fromWire(it)) }
    }

    @Test
    fun talkEncodesExactlyAsFormat1() {
        assertEquals(1L, payload().format)
        assertEquals(format1Text, String(payload().encode(), Charsets.UTF_8))
    }

    @Test
    fun callAndTextEncodeAsFormat2WithKindLast() {
        for (k in listOf(PageKind.CALL, PageKind.TEXT)) {
            assertEquals(2L, payload(k).format)
            val expected = String(text("2", kind("\"${k.wire}\"")), Charsets.UTF_8)
            assertEquals(expected, String(payload(k).encode(), Charsets.UTF_8))
        }
    }

    @Test
    fun everyKindRoundTrips() {
        for (k in PageKind.entries) {
            val bytes = payload(k).encode()
            val parsed = EnvelopePayload.parse(bytes)
            assertEquals(k, parsed.kind)
            assertEquals(pageId, parsed.pageId)
            assertEquals(setOf(recipient), parsed.keys.keys)
            assertArrayEquals(bytes, parsed.encode())
        }
    }

    /** The server's parse table (server/internal/pages/envelope_test.go, TestParseEnvelopeKind). */
    @Test
    fun parseTableMatchesTheServer() {
        val accepted = mapOf(
            "format 1 is talk" to (format1Text.toByteArray(Charsets.UTF_8) to PageKind.TALK),
            "format 2 call" to (text("2", kind("\"call\"")) to PageKind.CALL),
            "format 2 text" to (text("2", kind("\"text\"")) to PageKind.TEXT),
            "kind before the other fields" to (
                format1Text.replaceFirst("{\"format\":1,", "{\"kind\":\"call\",\"format\":2,")
                    .toByteArray(Charsets.UTF_8) to PageKind.CALL
                )
        )
        for ((name, case) in accepted) {
            val (bytes, want) = case
            val parsed = EnvelopePayload.parse(bytes)
            assertEquals(name, want, parsed.kind)
            assertEquals(name, pageId, parsed.pageId)
            assertEquals(name, 1, parsed.keys.size)
        }
        val rejected = mapOf(
            "format 2 talk" to text("2", kind("\"talk\"")),
            "format 2 without kind" to text("2"),
            "format 1 with kind" to text("1", kind("\"call\"")),
            "format 2 unknown kind" to text("2", kind("\"video\"")),
            "format 2 empty kind" to text("2", kind("\"\"")),
            "format 2 uppercase kind" to text("2", kind("\"CALL\"")),
            "format 2 kind not a string" to text("2", kind("1")),
            "format 2 null kind" to text("2", kind("null")),
            "format 2 kind and an unknown field" to text("2", kind("\"call\"") + ""","extra":1"""),
            "format 2 duplicate kind" to text("2", kind("\"call\"") + kind("\"call\"")),
            "format 3" to text("3", kind("\"call\"")),
            "format 0" to text("0"),
            "format as string" to text("\"2\"", kind("\"call\""))
        )
        for ((name, bytes) in rejected) assertMalformed(name, bytes)
    }

    @Test
    fun aBuiltCallPageIsReceivedWithItsKind() {
        val senderKeys = DeviceKeys.create(InMemoryDeviceKeyStore())
        val receiverKeys = DeviceKeys.create(InMemoryDeviceKeyStore())
        val senderUser = UUID.randomUUID().toString()
        fun entry(id: String, user: String, keys: DeviceKeys) =
            RosterDevice(id, user, "Name", "phone", true, keys.ed25519Public, keys.x25519Public)
        val devices = listOf(entry(fromDevice, senderUser, senderKeys), entry(recipient, toUser, receiverKeys))
        val roster = Roster(1, 1L, devices.sortedBy { it.id })
        val push = PagePush(pageId, "normal", senderUser)
        for (k in PageKind.entries) {
            val built = PageEnvelopes.build(roster, fromDevice, senderKeys, toUser, pageId, sessionId, "normal", 1L, k)
            assertEquals(k, built.payload.kind)
            val wire = SignedObject.fromWire(built.signed.toWire())
            assertEquals(if (k == PageKind.TALK) 1L else 2L, EnvelopePayload.parse(wire.payload).format)
            val result = PageEnvelopes.receive(roster, recipient, receiverKeys, wire, push)
            assertTrue(k.name, result is ReceiveResult.Accepted)
            assertEquals(k, (result as ReceiveResult.Accepted).envelope.kind)
            assertArrayEquals(built.sessionKey, result.sessionKey)
        }
    }
}
