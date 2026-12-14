package com.example.ptt.handoff

import com.example.ptt.crypto.Roster
import com.example.ptt.crypto.RosterDevice
import org.junit.Assert.assertEquals
import org.junit.Test

private const val SELF_USER = "11111111-1111-4111-8111-111111111111"
private const val MOM = "22222222-2222-4222-8222-222222222222"
private const val SELF_DEVICE = "33333333-3333-4333-8333-333333333333"
private const val MOM_DEVICE = "44444444-4444-4444-8444-444444444444"
private const val SELF_PHONE = "+15550100"
private const val MOM_PHONE = "+15550101"

class ChooserOptionsTest {
    private fun roster(phones: Map<String, String>) = Roster(
        1,
        1,
        listOf(
            RosterDevice(SELF_DEVICE, SELF_USER, "Sam", "Sam phone", true, ByteArray(32), ByteArray(32)),
            RosterDevice(MOM_DEVICE, MOM, "Mom", "Mom phone", false, ByteArray(32), ByteArray(32))
        ),
        phones
    )

    private val all = ChooserOptions(call = true, text = true)
    private val talkOnly = ChooserOptions(call = false, text = false)

    @Test
    fun callAndTextNeedANumberForBothPeople() {
        val table = listOf(
            mapOf(SELF_USER to SELF_PHONE, MOM to MOM_PHONE) to all,
            mapOf(SELF_USER to SELF_PHONE) to talkOnly,
            mapOf(MOM to MOM_PHONE) to talkOnly,
            emptyMap<String, String>() to talkOnly
        )
        table.forEach { (phones, expected) ->
            assertEquals("phones $phones", expected, chooserOptions(roster(phones), SELF_USER, MOM))
        }
    }

    @Test
    fun anUnknownSenderOffersOnlyTalk() {
        val both = roster(mapOf(SELF_USER to SELF_PHONE, MOM to MOM_PHONE))
        assertEquals(talkOnly, chooserOptions(both, "99999999-9999-4999-8999-999999999999", MOM))
        assertEquals(true, talkOnly.talk)
    }
}
