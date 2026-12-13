package com.example.ptt.crypto

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Roster formats 1 and 2 (docs/protocol.md section 4, ADR 0023): phone numbers in the signed roster. */
class RosterFormatTest {
    private val adminUser = "0b7e4c1d-9a2f-4e68-b3c5-71d0a9e2f845"
    private val kidUser = "1c8f5d2e-0b3a-4f79-a4d6-82e1b0f3a956"
    private val admin = device("11111111-1111-4111-8111-111111111111", adminUser, "Alex", admin = true)
    private val kid = device("22222222-2222-4222-8222-222222222222", kidUser, "Sam", admin = false)
    private val kid2 = device("33333333-3333-4333-8333-333333333333", kidUser, "Sam", admin = false)
    private val now = 1_789_920_000_000L

    private fun device(id: String, userId: String, name: String, admin: Boolean) = RosterDevice(
        id,
        userId,
        name,
        "$name's phone",
        admin,
        ByteArray(Validation.KEY_BYTES) { it.toByte() },
        ByteArray(Validation.KEY_BYTES) { (it + Validation.KEY_BYTES).toByte() }
    )

    private val family = Roster(7, now, listOf(admin, kid, kid2))

    /** [family]'s format 1 payload with the top-level `format` set to [format] and [extra] members appended. */
    private fun payload(format: Int, extra: String = ""): ByteArray {
        val base = String(family.encodePayload(), Charsets.UTF_8)
        return (base.replaceFirst("\"format\":1,", "\"format\":$format,").dropLast(1) + extra + "}")
            .toByteArray(Charsets.UTF_8)
    }

    private fun phones(json: String) = ""","phones":$json"""

    private fun assertMalformed(what: String, bytes: ByteArray) {
        try {
            Roster.parse(bytes)
            fail("$what: expected a ProtocolException")
        } catch (_: ProtocolException) {
            // expected
        }
    }

    @Test
    fun rosterWithoutNumbersEncodesExactlyAsFormat1() {
        // The bytes the format-1-only encoder wrote: a roster with no numbers must not change.
        val keys = """"ed25519":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8",""" +
            """"x25519":"ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8""""
        val expected = """{"format":1,"version":7,"issued_at":1789920000000,"devices":[""" +
            """{"id":"11111111-1111-4111-8111-111111111111","user_id":"$adminUser",""" +
            """"display_name":"Alex","device_name":"Alex's phone","admin":true,$keys},""" +
            """{"id":"22222222-2222-4222-8222-222222222222","user_id":"$kidUser",""" +
            """"display_name":"Sam","device_name":"Sam's phone","admin":false,$keys},""" +
            """{"id":"33333333-3333-4333-8333-333333333333","user_id":"$kidUser",""" +
            """"display_name":"Sam","device_name":"Sam's phone","admin":false,$keys}]}"""
        assertEquals(expected, String(family.encodePayload(), Charsets.UTF_8))
    }

    @Test
    fun format2EncodesSortedPhonesAfterDevices() {
        val roster = Roster(7, now, family.devices, mapOf(kidUser to "+15555550101", adminUser to "+15555550100"))
        val text = String(roster.encodePayload(), Charsets.UTF_8)
        val format1 = String(family.encodePayload(), Charsets.UTF_8)
        val expected = format1.replaceFirst("\"format\":1,", "\"format\":2,").dropLast(1) +
            ""","phones":{"$adminUser":"+15555550100","$kidUser":"+15555550101"}}"""
        assertEquals(expected, text)
    }

    @Test
    fun roundTripsBothFormats() {
        val format1 = Roster.parse(family.encodePayload())
        assertTrue(format1.phones.isEmpty())
        assertArrayEquals(family.encodePayload(), format1.encodePayload())

        val roster = Roster(7, now, family.devices, mapOf(adminUser to "+15555550100", kidUser to "+447700900123"))
        val format2 = Roster.parse(roster.encodePayload())
        assertEquals(roster.phones, format2.phones)
        assertEquals(roster.devices, format2.devices)
        assertEquals(7, format2.version)
        assertEquals("+15555550100", format2.phoneOf(adminUser))
        assertEquals("+447700900123", format2.phoneOf(kidUser))
        assertNull(format2.phoneOf("44444444-4444-4444-8444-444444444444"))
        assertArrayEquals(roster.encodePayload(), format2.encodePayload())
    }

    @Test
    fun parsesValidFormat2() {
        val roster = Roster.parse(payload(2, phones("""{"$kidUser":"+15555550101"}""")))
        assertEquals(mapOf(kidUser to "+15555550101"), roster.phones)
        // The shortest and longest E.164 numbers the rule allows.
        Roster.parse(payload(2, phones("""{"$kidUser":"+1234567","$adminUser":"+123456789012345"}""")))
    }

    @Test
    fun rejectsMalformedPhones() {
        val good = """"+15555550101""""
        val cases = mapOf(
            "format 1 with phones" to payload(1, phones("""{"$kidUser":$good}""")),
            "format 2 without phones" to payload(2),
            "format 2 with empty phones" to payload(2, phones("{}")),
            "format 3" to payload(3),
            "format 3 with phones" to payload(3, phones("""{"$kidUser":$good}""")),
            "unknown extra key" to payload(2, phones("""{"$kidUser":$good}""") + ""","extra":1"""),
            "phones not an object" to payload(2, phones("""[$good]""")),
            "no plus" to payload(2, phones("""{"$kidUser":"15555550101"}""")),
            "leading 0 after plus" to payload(2, phones("""{"$kidUser":"+05555550101"}""")),
            "6 digits" to payload(2, phones("""{"$kidUser":"+123456"}""")),
            "16 digits" to payload(2, phones("""{"$kidUser":"+1234567890123456"}""")),
            "non-digit" to payload(2, phones("""{"$kidUser":"+1555555010a"}""")),
            "space" to payload(2, phones("""{"$kidUser":"+1 5555550101"}""")),
            "non-ASCII digit" to payload(2, phones("""{"$kidUser":"+1555555010٣"}""")),
            "number not a string" to payload(2, phones("""{"$kidUser":15555550101}""")),
            "null number" to payload(2, phones("""{"$kidUser":null}""")),
            "non-canonical UUID key" to payload(2, phones("""{"${kidUser.uppercase()}":$good}""")),
            "not a listed user" to payload(2, phones("""{"44444444-4444-4444-8444-444444444444":$good}""")),
            "device id, not user id" to payload(2, phones("""{"${kid.id}":$good}""")),
            "one bad among good" to payload(2, phones("""{"$adminUser":$good,"$kidUser":"+1"}"""))
        )
        cases.forEach { (what, bytes) -> assertMalformed(what, bytes) }
    }

    @Test
    fun encoderRejectsInvalidPhones() {
        val stranger = "44444444-4444-4444-8444-444444444444"
        for (bad in listOf(mapOf(kidUser to "5555550101"), mapOf(stranger to "+15555550101"))) {
            try {
                Roster(7, now, family.devices, bad).encodePayload()
                fail("expected a ProtocolException for $bad")
            } catch (_: ProtocolException) {
                // expected
            }
        }
    }

    @Test
    fun verifierAcceptsFormat2AndRejectsMalformedPhonesAsMalformed() {
        val keys = DeviceKeys.create(InMemoryDeviceKeyStore())
        val signer =
            RosterDevice(admin.id, adminUser, "Alex", "Alex's phone", true, keys.ed25519Public, keys.x25519Public)
        val current = Roster(1, now, listOf(signer))
        val next = Roster(2, now + 1, listOf(signer, kid), mapOf(kidUser to "+15555550101"))

        val decision = RosterVerifier.accept(current, emptyList(), null, RosterEditor.sign(next, signer.id, keys))
        assertTrue("expected acceptance", decision is RosterDecision.Accepted)
        assertEquals("+15555550101", (decision as RosterDecision.Accepted).roster.phoneOf(kidUser))

        val bad = String(next.encodePayload(), Charsets.UTF_8).replaceFirst("\"format\":2,", "\"format\":1,")
        val signed = keys.signObject(Contexts.ROSTER, signer.id, bad.toByteArray(Charsets.UTF_8))
        val rejected = RosterVerifier.accept(current, emptyList(), null, signed)
        assertTrue("expected rejection", rejected is RosterDecision.Rejected)
        assertEquals(RosterRejection.MALFORMED_PAYLOAD, (rejected as RosterDecision.Rejected).reason)
    }

    @Test
    fun editorCarriesPhonesThroughEveryEdit() {
        val numbers = mapOf(adminUser to "+15555550100", kidUser to "+15555550101")
        val base = Roster(3, now, listOf(admin, kid), numbers)

        val added = RosterEditor.addDevice(base, kid2, now + 1)
        assertEquals(numbers, added.phones)
        assertEquals(4, added.version)

        // Removing one of Sam's two devices keeps Sam's number.
        val oneRemoved = RosterEditor.removeDevice(added, kid.id, now + 2)
        assertEquals(numbers, oneRemoved.phones)

        // Removing Sam's last device drops Sam's number.
        val lastRemoved = RosterEditor.removeDevice(oneRemoved, kid2.id, now + 3)
        assertEquals(mapOf(adminUser to "+15555550100"), lastRemoved.phones)
        assertEquals(lastRemoved.phones, Roster.parse(lastRemoved.encodePayload()).phones)
    }

    @Test
    fun removingTheLastNumberedUserFallsBackToFormat1() {
        val base = Roster(3, now, listOf(admin, kid), mapOf(kidUser to "+15555550101"))
        val removed = RosterEditor.removeDevice(base, kid.id, now + 1)
        assertTrue(removed.phones.isEmpty())
        val text = String(removed.encodePayload(), Charsets.UTF_8)
        assertTrue(text, text.startsWith("{\"format\":1,") && !text.contains("phones"))
    }

    @Test
    fun bootstrapHasNoPhones() {
        val r1 = RosterEditor.bootstrap(admin, now)
        assertTrue(r1.phones.isEmpty())
        assertNull(r1.phoneOf(adminUser))
    }
}
