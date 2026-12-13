package com.example.ptt.talk

import com.example.ptt.alert.AlertEngine
import com.example.ptt.alert.IncomingPage
import com.example.ptt.crypto.B64u
import com.example.ptt.crypto.DeviceKeys
import com.example.ptt.crypto.DropReason
import com.example.ptt.crypto.EnvelopePayload
import com.example.ptt.crypto.PageEnvelopes
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.PagePush
import com.example.ptt.crypto.ReceiveResult
import com.example.ptt.crypto.RecoveryResult
import com.example.ptt.crypto.SenderKeys
import com.example.ptt.crypto.SignedObject
import com.example.ptt.data.OutboxDao
import com.example.ptt.data.OutboxEntity
import com.example.ptt.data.OutboxKind
import com.example.ptt.data.PageRole
import com.example.ptt.handoff.ChooserOptions
import com.example.ptt.net.CreatePageRequest
import com.example.ptt.push.SentPage
import com.example.ptt.setup.ADMIN_USER
import com.example.ptt.setup.ISSUED_AT
import com.example.ptt.setup.USER
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

private const val OLD = "11111111-1111-4111-8111-111111111111"
private const val NOBODY = "99999999-9999-4999-8999-999999999999"

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class PageSenderTest {
    @get:Rule
    val tmp = TemporaryFolder()
    private lateinit var h: SenderHarness
    private val f get() = h.f
    private val api get() = h.api
    private val notices get() = h.notices
    private val keys get() = h.keys
    private val roster get() = h.roster
    private val patA get() = h.patA
    private val patB get() = h.patB

    @Before
    fun setUp() {
        h = SenderHarness(tmp.newFolder())
    }

    @After
    fun tearDown() {
        h.close()
    }

    private fun TestScope.rig() = with(h) { rig() }

    private suspend fun rows() = f.db.outboxDao().all()

    private fun requestOf(row: OutboxEntity) = Json.decodeFromString(CreatePageRequest.serializer(), row.body)

    private fun toSigned(request: CreatePageRequest) = SignedObject(
        B64u.decode(request.envelope.payload),
        request.envelope.signer,
        B64u.decode(request.envelope.sig)
    )

    @Test
    fun theEnvelopeWrapsExactlyTheRosterDevicesOfTheRecipient() = runTest {
        val rig = rig()
        val result = rig.sender.send(ADMIN_USER, "urgent") as SendResult.Sent
        val row = rows().single()
        assertEquals(OutboxKind.PAGE, row.kind)
        val request = Json.decodeFromString(CreatePageRequest.serializer(), row.body)
        assertEquals(result.pageId, request.id)
        assertEquals(ADMIN_USER, request.to)
        assertEquals("urgent", request.level)
        val signed = toSigned(request)
        assertEquals(SELF, signed.signer)
        val payload = EnvelopePayload.parse(signed.payload)
        assertEquals(setOf(patA.id, patB.id), payload.keys.keys)
        assertEquals(request.id, payload.pageId)
        assertEquals(request.sessionId, payload.sessionId)
        assertEquals(ISSUED_AT, payload.createdAt)
        val push = PagePush(request.id, "urgent", USER)
        val gotA = PageEnvelopes.receive(roster, patA.id, patA.keys, signed, push) as ReceiveResult.Accepted
        val gotB = PageEnvelopes.receive(roster, patB.id, patB.keys, signed, push) as ReceiveResult.Accepted
        assertArrayEquals(gotA.sessionKey, gotB.sessionKey)
        // The sender keeps the same key in memory for the audio session; nobody else in the family can open it.
        assertArrayEquals(gotA.sessionKey, keys.get(request.id))
        val outsider = PageEnvelopes.receive(roster, LEE, h.leeKeys, signed, push) as ReceiveResult.Dropped
        assertEquals(DropReason.NOT_FOR_THIS_USER, outsider.reason)
    }

    @Test
    fun theSenderKeyIsKeptInMemoryNextToTheKeyAndNeverSentOrStored() = runTest {
        val rig = rig()
        val pageId = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        val senderKey = keys.senderKey(pageId)!!
        assertEquals(SELF, senderKey.signer)
        val own = DeviceKeys.load(f.keyStore)
        val result = SenderKeys.recover(
            SELF,
            own.ed25519Public,
            own,
            pageId,
            toSigned(requestOf(rows().single())),
            senderKey
        )
        assertArrayEquals(keys.get(pageId), (result as RecoveryResult.Recovered).sessionKey)
        val everything = rows().joinToString("\n") { it.body } + f.activePage.current().toString()
        listOf(B64u.encode(senderKey.payload), B64u.encode(senderKey.sig), B64u.encode(keys.get(pageId)!!)).forEach {
            assertFalse("persisted state leaks the sender key or the session key", it in everything)
        }
        keys.clear(pageId)
        assertNull(keys.senderKey(pageId))
    }

    @Test
    fun theSendersRowIsStoredBeforeTheRequestIsQueued() = runTest {
        val rig = rig()
        val pageId = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        val row = f.activePage.current()!!
        assertEquals(pageId, row.pageId)
        assertEquals(PageRole.SENDER, row.role)
        assertEquals(ADMIN_USER, row.peerUserId)
        assertEquals("normal", row.level)
        assertEquals("sending", row.state)
        assertEquals(listOf(OutboxKind.PAGE), rows().map { it.kind })
        runCurrent()
        assertEquals(listOf("page:$pageId"), api.calls)
    }

    @Test
    fun aRecipientWithNoDevicesSendsNothing() = runTest {
        val rig = rig()
        assertEquals(SendResult.NoDevices, rig.sender.send(NOBODY, "normal"))
        assertTrue(rows().isEmpty())
        assertNull(f.activePage.current())
    }

    @Test
    fun unusableDeviceKeysSurfaceAndSendNothing() = runTest {
        val rig = rig()
        f.keyStore.failLoadTimes = 1
        assertEquals(SendResult.KeysUnavailable, rig.sender.send(ADMIN_USER, "normal"))
        assertTrue(rows().isEmpty())
        assertNull(f.activePage.current())
    }

    @Test
    fun anUnenrolledPhoneIsNotReady() = runTest {
        val rig = rig()
        f.tokens.clear()
        assertEquals(SendResult.NotReady, rig.sender.send(ADMIN_USER, "normal"))
        assertTrue(rows().isEmpty())
    }

    @Test(timeout = 60_000)
    fun anOutdatedAppSendsNothingButStillRingsAnIncomingPage() = runTest {
        val rig = rig()
        h.updateRequired = true
        assertEquals(SendResult.UpdateRequired, rig.sender.send(ADMIN_USER, "normal"))
        assertEquals(SendOutcome.UpdateRequired, rig.sender.attempt(ADMIN_USER, "Pat", "normal", false))
        assertTrue(rows().isEmpty())
        assertNull(f.activePage.current())
        rig.engine.start(IncomingPage(OLD, "normal", ADMIN_USER, "Pat", "session-1"))
        assertTrue(rig.engine.knows(OLD))
    }

    // --- one page or session at a time ---

    @Test
    fun aLiveSentPageAsksFirstAndChangesNothingWithoutConfirmation() = runTest {
        val rig = rig()
        val old = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        val before = rows()
        assertEquals(SendResult.Busy("Pat"), rig.sender.send(LEE_USER, "urgent"))
        assertEquals(before, rows())
        assertEquals(old, f.activePage.current()?.pageId)
        assertTrue(keys.has(old))
    }

    @Test
    fun confirmingEndsAnUnsentPageLocallyAndSendsTheNewOne() = runTest {
        val rig = rig()
        val old = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        val new = (rig.sender.send(LEE_USER, "urgent", endCurrent = true) as SendResult.Sent).pageId
        assertEquals(setOf(OutboxKind.PAGE, OutboxKind.CANCEL), rows().map { it.kind }.toSet())
        assertFalse(keys.has(old))
        assertTrue(keys.has(new))
        assertEquals(new, f.activePage.current()?.pageId)
        runCurrent()
        // The first page never left the phone: ADR 0007's attempts == 0 collapse, driven from here.
        assertEquals(listOf("page:$new"), api.calls)
        assertTrue(rows().isEmpty())
    }

    @Test
    fun confirmingEndsASentPageWithACancelAfterIt() = runTest {
        val rig = rig()
        val old = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        runCurrent()
        val new = (rig.sender.send(LEE_USER, "normal", endCurrent = true) as SendResult.Sent).pageId
        runCurrent()
        assertEquals(listOf("page:$old", "cancel:$old", "page:$new"), api.calls)
    }

    @Test
    fun anAnsweredPageIsEndedWithTheAnswerersCancel() = runTest {
        val rig = rig()
        rig.engine.start(IncomingPage(OLD, "normal", ADMIN_USER, "Pat", "session-1"))
        keys.put(OLD, ByteArray(32) { 1 })
        rig.engine.answer(OLD)
        assertEquals(PageRole.RECEIVER, f.activePage.current()?.role)
        assertEquals(SendResult.Busy("Pat"), rig.sender.send(LEE_USER, "normal"))
        assertEquals(listOf(OutboxKind.ANSWER), rows().map { it.kind })
        val new = (rig.sender.send(LEE_USER, "normal", endCurrent = true) as SendResult.Sent).pageId
        assertEquals(setOf(OutboxKind.ANSWER, OutboxKind.CANCEL, OutboxKind.PAGE), rows().map { it.kind }.toSet())
        assertEquals(OLD, rows().single { it.kind == OutboxKind.CANCEL }.pageId)
        assertEquals(new, f.activePage.current()?.pageId)
        assertFalse(rig.engine.knows(OLD))
        assertFalse(keys.has(OLD))
        // Cleared when it was answered, and again when it was ended.
        assertEquals(2, notices.count("clear:$OLD"))
    }

    @Test
    fun aRingingPageIsAcknowledgedNotCancelled() = runTest {
        val rig = rig()
        rig.engine.start(IncomingPage(OLD, "normal", ADMIN_USER, "Pat", "session-1"))
        keys.put(OLD, ByteArray(32) { 1 })
        f.activePage.start(OLD, PageRole.RECEIVER, "session-1", ADMIN_USER, "normal", "ringing")
        assertEquals(SendResult.Busy("Pat"), rig.sender.send(LEE_USER, "normal"))
        assertTrue(rows().isEmpty())
        assertTrue(rig.engine.isAlerting)
        val new = (rig.sender.send(LEE_USER, "normal", endCurrent = true) as SendResult.Sent).pageId
        // Its notification is gone too: it cannot be answered over the new page later.
        assertFalse(rig.engine.knows(OLD))
        assertEquals(1, notices.count("clear:$OLD"))
        assertEquals(setOf(OutboxKind.ACKNOWLEDGE, OutboxKind.PAGE), rows().map { it.kind }.toSet())
        assertFalse(rows().any { it.kind == OutboxKind.CANCEL })
        assertFalse(rig.engine.isAlerting)
        assertEquals(new, f.activePage.current()?.pageId)
    }

    @Test
    fun aPageThatIsOverDoesNotNeedConfirmation() = runTest {
        val rig = rig()
        f.activePage.start(OLD, PageRole.SENDER, "session-1", ADMIN_USER, "normal", "failed")
        assertTrue(rig.sender.send(LEE_USER, "normal") is SendResult.Sent)
        assertEquals(listOf(OutboxKind.PAGE), rows().map { it.kind })
    }

    @Test
    fun aSendingRowOlderThanTheSendWindowIsStale() = runTest {
        val rig = rig()
        f.activePage.start(OLD, PageRole.SENDER, "session-1", ADMIN_USER, "normal", "sending")
        testScheduler.advanceTimeBy(17 * 60 * 1_000L)
        assertTrue(rig.sender.send(LEE_USER, "normal") is SendResult.Sent)
    }

    // --- a page to yourself (the Test alert) ---

    @Test
    fun aPageToYourselfWrapsForEveryDeviceAndLeavesTheKeyToTheReceiver() = runTest {
        val rig = rig()
        val result = rig.sender.sendToSelf("urgent") as SendResult.Sent
        val request = Json.decodeFromString(CreatePageRequest.serializer(), rows().single().body)
        assertEquals(USER, request.to)
        assertEquals(setOf(SELF), EnvelopePayload.parse(toSigned(request).payload).keys.keys)
        // The receive path refuses a page whose key is already held, so the sender must not hold it.
        assertFalse(keys.has(result.pageId))
        assertNull("nothing to send: a self page has no live session", keys.senderKey(result.pageId))
        assertEquals(PageRole.SENDER, f.activePage.current()?.role)
    }

    @Test
    fun aPageThatCouldNotBeQueuedLeavesNoRowBehind() = runTest {
        val real = f.db.outboxDao()
        val failing = object : OutboxDao by real {
            override suspend fun insert(row: OutboxEntity): Long = error("disk full")
        }
        val rig = h.rig(backgroundScope, failing) { ISSUED_AT + currentTime }
        assertEquals(SendResult.Error, rig.sender.send(ADMIN_USER, "normal"))
        assertNull(f.activePage.current())
        assertTrue(rows().isEmpty())
    }

    @Test
    fun aPageToYourselfIsRememberedForTheSenderPushes() = runTest {
        val rig = rig()
        val id = (rig.sender.sendToSelf("normal") as SendResult.Sent).pageId
        assertTrue(h.selfPages.contains(id))
        val other = (rig.sender.send(ADMIN_USER, "normal", endCurrent = true) as SendResult.Sent).pageId
        assertFalse(h.selfPages.contains(other))
    }

    @Test
    fun eachKindSetsTheRequestTheEnvelopeAndTheRow() = runTest {
        val rig = rig()
        val talk = (rig.sender.send(ADMIN_USER, "normal") as SendResult.Sent).pageId
        val talkRow = rows().single { it.pageId == talk && it.kind == OutboxKind.PAGE }
        // A talk request is the same bytes as before call pages: no `kind` key, under the app's JSON settings too.
        val appJson = Json {
            explicitNulls = false
            encodeDefaults = false
        }
        val talkRequest = requestOf(talkRow)
        assertNull(talkRequest.kind)
        assertFalse(Json.parseToJsonElement(talkRow.body).jsonObject.containsKey("kind"))
        assertFalse(appJson.encodeToString(CreatePageRequest.serializer(), talkRequest).contains("\"kind\""))
        val talkPayload = EnvelopePayload.parse(toSigned(talkRequest).payload)
        assertEquals(1L, talkPayload.format)
        assertEquals(PageKind.TALK, talkPayload.kind)
        assertEquals(PageKind.TALK, f.activePage.current()!!.kind)

        val call = (rig.sender.send(LEE_USER, "urgent", PageKind.CALL, endCurrent = true) as SendResult.Sent).pageId
        val callRow = rows().single { it.pageId == call && it.kind == OutboxKind.PAGE }
        assertTrue(Json.parseToJsonElement(callRow.body).jsonObject.containsKey("kind"))
        val callRequest = requestOf(callRow)
        assertEquals("call", callRequest.kind)
        assertTrue(appJson.encodeToString(CreatePageRequest.serializer(), callRequest).contains("\"kind\":\"call\""))
        val callPayload = EnvelopePayload.parse(toSigned(callRequest).payload)
        assertEquals(2L, callPayload.format)
        assertEquals(PageKind.CALL, callPayload.kind)
        val row = f.activePage.current()!!
        assertEquals(call, row.pageId)
        assertEquals(PageKind.CALL, row.kind)
        assertEquals(PageRole.SENDER, row.role)
        // Remembered beyond the row, for an answer that arrives after it is gone.
        assertEquals(SentPage(PageKind.TALK, "Pat"), h.sentPages.get(talk))
        assertEquals(SentPage(PageKind.CALL, "Lee"), h.sentPages.get(call))
    }

    @Test
    fun aTestAlertStaysTalk() = runTest {
        val rig = rig()
        val self = (rig.sender.sendToSelf("normal") as SendResult.Sent).pageId
        val request = requestOf(rows().single { it.pageId == self && it.kind == OutboxKind.PAGE })
        assertNull(request.kind)
    }

    @Test
    fun theChooserOffersCallAndTextOnlyWithBothNumbers() = runTest {
        val rig = rig()
        val talkOnly = ChooserOptions(call = false, text = false)
        assertEquals(talkOnly, rig.sender.options(ADMIN_USER))
        h.holdPhones(mapOf(USER to "+15550100", ADMIN_USER to "+15550101"))
        assertEquals(ChooserOptions(call = true, text = true), rig.sender.options(ADMIN_USER))
        assertEquals(talkOnly, rig.sender.options(LEE_USER))
        // Not enrolled: this phone's own user is unknown.
        f.tokens.clear()
        assertEquals(talkOnly, rig.sender.options(ADMIN_USER))
        f.rosters.clear()
        assertEquals(talkOnly, rig.sender.options(ADMIN_USER))
    }
}
