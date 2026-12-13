package com.example.ptt.setup

import com.example.ptt.crypto.Contexts
import com.example.ptt.crypto.Roster
import com.example.ptt.crypto.RosterDevice
import com.example.ptt.crypto.SignedObject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** Setting, changing and clearing a person's phone number from Settings > Devices (ADR 0023). */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class DevicesPhoneTest {
    @get:Rule
    val tmp = TemporaryFolder()
    private lateinit var h: AdminHarness
    private val f get() = h.f
    private val other = NewPhone()
    private lateinit var vm: DevicesViewModel

    @Before
    fun setUp() = runBlocking {
        Dispatchers.setMain(Dispatchers.Unconfined)
        h = AdminHarness(tmp.newFolder())
        h.enrollAsBootstrapAdmin()
        h.storeRoster(2, listOf(h.self, other.entry))
        vm = h.devicesViewModel()
    }

    @After
    fun tearDown() {
        f.close()
        Dispatchers.resetMain()
    }

    /** Runs [action] and waits until the view model is no longer busy. */
    private fun settle(action: () -> Unit): DevicesUi {
        action()
        val deadline = System.currentTimeMillis() + 10_000
        while (vm.ui.value.busy) {
            check(System.currentTimeMillis() < deadline) { "timed out waiting for the publish" }
            Thread.sleep(10)
        }
        return vm.ui.value
    }

    private fun stored(): Roster = runBlocking { f.rosters.roster.first().toRoster()!! }

    private fun lastPut(): String = h.rosterPutBodies().last()

    private fun payloadText(wire: String) = String(SignedObject.fromWire(wire).payload, Charsets.UTF_8)

    @Test
    fun setPublishesAFormat2RosterWithTheTrimmedNumber() {
        f.fake.reply("PUT", "/v1/roster", 204)

        val ui = settle { vm.setPhone(other.userId, "  +15555550101 ") }

        assertEquals(DevicesUi(message = DevicesMessage.PHONE_SAVED), ui)
        assertEquals(1, h.puts())
        val published = h.roster(lastPut())
        assertEquals(3, published.version)
        assertEquals(mapOf(other.userId to "+15555550101"), published.phones)
        assertTrue(payloadText(lastPut()).startsWith("{\"format\":2,"))
        assertEquals("+15555550101", stored().phoneOf(other.userId))
        val people = runBlocking { vm.view.first() }!!.phones
        assertEquals("+15555550101", people.single { it.userId == other.userId }.phone)
        assertNull(people.single { it.userId == h.self.userId }.phone)
    }

    @Test
    fun changeReplacesTheNumberInTheNextVersion() {
        f.fake.reply("PUT", "/v1/roster", 204)
        settle { vm.setPhone(other.userId, "+15555550101") }

        val ui = settle { vm.setPhone(other.userId, "+447700900123") }

        assertEquals(DevicesMessage.PHONE_SAVED, ui.message)
        assertEquals(2, h.puts())
        val published = h.roster(lastPut())
        assertEquals(4, published.version)
        assertEquals(mapOf(other.userId to "+447700900123"), published.phones)
        assertEquals("+447700900123", stored().phoneOf(other.userId))
    }

    @Test
    fun clearingTheLastNumberPublishesFormat1Again() {
        f.fake.reply("PUT", "/v1/roster", 204)
        settle { vm.setPhone(h.self.userId, "+15555550100") }
        settle { vm.setPhone(other.userId, "+15555550101") }

        // Null and blank both clear.
        assertEquals(DevicesMessage.PHONE_CLEARED, settle { vm.setPhone(other.userId, null) }.message)
        assertEquals(mapOf(h.self.userId to "+15555550100"), h.roster(lastPut()).phones)
        assertEquals(DevicesMessage.PHONE_CLEARED, settle { vm.setPhone(h.self.userId, "   ") }.message)

        assertEquals(4, h.puts())
        val text = payloadText(lastPut())
        assertTrue(text, text.startsWith("{\"format\":1,") && !text.contains("phones"))
        assertEquals(6, stored().version)
        assertTrue(stored().phones.isEmpty())
    }

    @Test
    fun anUnchangedNumberPublishesNothing() {
        f.fake.reply("PUT", "/v1/roster", 204)
        assertEquals(DevicesMessage.PHONE_CLEARED, settle { vm.setPhone(other.userId, null) }.message)
        settle { vm.setPhone(other.userId, "+15555550101") }
        assertEquals(DevicesMessage.PHONE_SAVED, settle { vm.setPhone(other.userId, "+15555550101") }.message)
        assertEquals(1, h.puts())
    }

    @Test
    fun invalidInputPublishesNothingAndShowsTheError() {
        f.fake.reply("PUT", "/v1/roster", 204)
        val tooShort = "+123456"
        val tooLong = "+1234567890123456"
        for (bad in listOf("5555550101", "+05555550101", "+1 555 555 0101", tooShort, tooLong, "+1555abc0101")) {
            val ui = settle { vm.setPhone(other.userId, bad) }
            assertEquals(bad, DevicesUi(phoneError = PhoneError.INVALID_NUMBER), ui)
        }
        assertEquals(0, h.puts())
        assertEquals(2, stored().version)
    }

    @Test
    fun aPublishFailureShowsTheErrorAndLeavesTheRosterUnchanged() {
        for ((attempt, status) in listOf(503, 400).withIndex()) {
            f.fake.reply("PUT", "/v1/roster", status)
            val ui = settle { vm.setPhone(other.userId, "+15555550101") }
            assertEquals(DevicesUi(phoneError = PhoneError.FAILED), ui)
            // One PUT per attempt: nothing retries a failed publish behind the admin's back.
            assertEquals(attempt + 1, h.puts())
        }
        assertEquals(2, stored().version)
        assertNull(stored().phoneOf(other.userId))
    }

    /** A roster signed by [signer] (an admin in the roster it follows) with [phones]. */
    private fun signed(signer: NewPhone, version: Long, devices: List<RosterDevice>, phones: Map<String, String>) =
        signer.keys.signObject(
            Contexts.ROSTER,
            signer.id,
            Roster(version, ISSUED_AT, devices.sortedBy { it.id }, phones).encodePayload()
        ).toWire()

    @Test
    fun aStalePublishReappliesTheNumberOnTheNewerRoster() = runBlocking {
        val admin2 = NewPhone(displayName = "Pat", admin = true)
        h.storeRoster(3, listOf(h.self, other.entry, admin2.entry))
        // Meanwhile another admin set this admin's number on the server (v4).
        val selfNumber = mapOf(h.self.userId to "+15555550100")
        f.serveRoster(signed(admin2, 4, listOf(h.self, other.entry, admin2.entry), selfNumber))
        var puts = 0
        f.fake.on("PUT", "/v1/roster") {
            if (puts++ == 0) FakeServer.response(409, """{"error":"roster_stale"}""") else FakeServer.response(204)
        }

        val ui = settle { vm.setPhone(other.userId, "+15555550101") }

        assertEquals(DevicesUi(message = DevicesMessage.PHONE_SAVED), ui)
        assertEquals(2, h.puts())
        val published = h.roster(lastPut())
        assertEquals(5, published.version)
        assertEquals(selfNumber + (other.userId to "+15555550101"), published.phones)
        assertEquals(5, stored().version)
        assertEquals(published.phones, stored().phones)
    }

    @Test
    fun aPhoneNoLongerAnAdminPublishesNothing() = runBlocking {
        val admin2 = NewPhone(displayName = "Pat", admin = true)
        h.storeRoster(3, listOf(h.self, other.entry, admin2.entry))
        // Another admin demotes this phone (v4), and this phone syncs it.
        f.serveRoster(signed(admin2, 4, listOf(f.selfEntry(admin = false), other.entry, admin2.entry), emptyMap()))
        f.sync.sync()
        assertEquals(4, stored().version)
        f.fake.reply("PUT", "/v1/roster", 204)

        val ui = settle { vm.setPhone(other.userId, "+15555550101") }

        assertEquals(DevicesUi(phoneError = PhoneError.NOT_ADMIN), ui)
        assertEquals(0, h.puts())
    }

    @Test
    fun aLockedPhonePublishesNothing() {
        f.fake.reply("PUT", "/v1/roster", 204)
        h.locked = true
        assertEquals(DevicesUi(phoneError = PhoneError.LOCKED), settle { vm.setPhone(other.userId, "+15555550101") })
        assertEquals(0, h.puts())
    }

    @Test
    fun anUnknownPersonPublishesNothing() {
        f.fake.reply("PUT", "/v1/roster", 204)
        val stranger = NewPhone()
        assertEquals(
            DevicesUi(phoneError = PhoneError.UNKNOWN_USER),
            settle { vm.setPhone(stranger.userId, "+15555550101") }
        )
        assertEquals(0, h.puts())
    }
}
