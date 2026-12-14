package com.example.ptt.handoff

import android.content.Intent
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.example.ptt.alert.AlertEngine
import com.example.ptt.alert.FakeDevices
import com.example.ptt.alert.FakeNotices
import com.example.ptt.alert.FakeServiceControl
import com.example.ptt.alert.IncomingPage
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.Roster
import com.example.ptt.data.ActivePageRepository
import com.example.ptt.data.AlertSettings
import com.example.ptt.data.OutboxKind
import com.example.ptt.data.PageRole
import com.example.ptt.data.PttDatabase
import com.example.ptt.data.TestDb
import com.example.ptt.outbox.Backoff
import com.example.ptt.outbox.FakePttApi
import com.example.ptt.outbox.Outbox
import com.example.ptt.outbox.VirtualClock
import com.example.ptt.push.SessionKeys
import kotlin.random.Random
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

private const val SENDER = "33333333-3333-4333-8333-333333333333"
private const val OTHER = "44444444-4444-4444-8444-444444444444"
private const val PAGE = "11111111-1111-4111-8111-111111111111"
private const val NUMBER = "+15550100123"

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class HandoffTest {
    private val roster = Roster(1, 0, emptyList(), mapOf(SENDER to NUMBER))

    // --- handoffFor ---

    @Test
    fun eachKindWithAndWithoutANumber() {
        assertNull(handoffFor(PageKind.TALK, SENDER, roster))
        assertEquals(Handoff.Call(NUMBER), handoffFor(PageKind.CALL, SENDER, roster))
        assertEquals(Handoff.Text(NUMBER), handoffFor(PageKind.TEXT, SENDER, roster))
        assertNull(handoffFor(PageKind.TALK, OTHER, roster))
        assertEquals(Handoff.Call(null), handoffFor(PageKind.CALL, OTHER, roster))
        assertEquals(Handoff.Text(null), handoffFor(PageKind.TEXT, OTHER, roster))
    }

    // --- intent mapping ---

    @Test
    fun aCallWithANumberAndThePermissionPlacesTheCall() {
        val intent = Handoff.Call(NUMBER).intent(canCall = true)
        assertEquals(Intent.ACTION_CALL, intent.action)
        assertEquals("tel", intent.data?.scheme)
        assertEquals(NUMBER, intent.data?.schemeSpecificPart)
    }

    @Test
    fun aCallWithoutThePermissionOpensTheDialerWithTheNumber() {
        val intent = Handoff.Call(NUMBER).intent(canCall = false)
        assertEquals(Intent.ACTION_DIAL, intent.action)
        assertEquals("tel", intent.data?.scheme)
        assertEquals(NUMBER, intent.data?.schemeSpecificPart)
    }

    @Test
    fun aCallWithoutANumberOpensThePlainDialerEvenWithThePermission() {
        for (canCall in listOf(true, false)) {
            val intent = Handoff.Call(null).intent(canCall)
            assertEquals(Intent.ACTION_DIAL, intent.action)
            assertNull(intent.data)
        }
    }

    @Test
    fun aTextOpensTheSmsThreadWithOrWithoutANumber() {
        for (canCall in listOf(true, false)) {
            val intent = Handoff.Text(NUMBER).intent(canCall)
            assertEquals(Intent.ACTION_SENDTO, intent.action)
            assertEquals("smsto", intent.data?.scheme)
            assertEquals(NUMBER, intent.data?.schemeSpecificPart)
        }
        val empty = Handoff.Text(null).intent(canCall = true)
        assertEquals(Intent.ACTION_SENDTO, empty.action)
        assertEquals(Uri.parse("smsto:"), empty.data)
    }

    // --- the activity's intent contract ---

    @Test
    fun theHandoffIntentCarriesThePageAndRejectsATalkPage() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val page = HandoffPage(PAGE, PageKind.CALL, SENDER, "Mom")
        val intent = HandoffIntents.intent(context, page, HandoffIntents.MODE_INCOMING)
        assertEquals(HandoffActivity::class.java.name, intent.component?.className)
        assertEquals(page, HandoffIntents.page(intent))
        assertEquals(HandoffIntents.MODE_INCOMING, intent.getStringExtra(HandoffIntents.EXTRA_MODE))
        // Each mode of a page is its own PendingIntent.
        assertFalse(intent.filterEquals(HandoffIntents.intent(context, page, HandoffIntents.MODE_ANSWER)))
        assertNull(HandoffIntents.page(Intent(intent).putExtra(HandoffIntents.EXTRA_KIND, "talk")))
        assertNull(HandoffIntents.page(Intent(intent).apply { removeExtra(HandoffIntents.EXTRA_FROM_USER) }))
    }

    // --- the answer path, with a fake keyguard ---

    /** [whileUp] runs while the unlock prompt would be showing, e.g. the page ending meanwhile. */
    private class FakeKeyguard(
        override var isLocked: Boolean,
        private val unlocks: Boolean,
        private val whileUp: suspend () -> Unit = {}
    ) : KeyguardGate {
        var asked = 0

        override suspend fun dismiss(): Boolean {
            asked++
            whileUp()
            if (unlocks) isLocked = false
            return unlocks
        }
    }

    private class Steps(private val live: Boolean = true) {
        val log = mutableListOf<String>()
        val answer: suspend (String) -> Boolean = {
            log += "answer:$it"
            live
        }
        val start: (Intent) -> Unit = { log += "start:${it.action}" }
    }

    @Test
    fun aPageThatEndedDuringTheUnlockStartsNothing() = runBlocking {
        val keyguard = FakeKeyguard(isLocked = true, unlocks = true)
        val steps = Steps(live = false)
        assertFalse(answerAndHandOff(PAGE, Handoff.Call(NUMBER).intent(true), keyguard, steps.answer, steps.start))
        assertEquals(listOf("answer:$PAGE"), steps.log)
    }

    @Test
    fun anUnlockAnswersThenHandsOffInThatOrder() = runBlocking {
        val keyguard = FakeKeyguard(isLocked = true, unlocks = true)
        val steps = Steps()
        assertTrue(answerAndHandOff(PAGE, Handoff.Call(NUMBER).intent(true), keyguard, steps.answer, steps.start))
        assertEquals(1, keyguard.asked)
        assertEquals(listOf("answer:$PAGE", "start:${Intent.ACTION_CALL}"), steps.log)
    }

    @Test
    fun aCancelledUnlockAnswersNothingAndStartsNothing() = runBlocking {
        val keyguard = FakeKeyguard(isLocked = true, unlocks = false)
        val steps = Steps()
        assertFalse(answerAndHandOff(PAGE, Handoff.Text(NUMBER).intent(true), keyguard, steps.answer, steps.start))
        assertEquals(1, keyguard.asked)
        assertEquals(emptyList<String>(), steps.log)
    }

    @Test
    fun anUnlockedPhoneIsNotAskedToUnlock() = runBlocking {
        val keyguard = FakeKeyguard(isLocked = false, unlocks = false)
        val steps = Steps()
        assertTrue(answerAndHandOff(PAGE, Handoff.Call(NUMBER).intent(false), keyguard, steps.answer, steps.start))
        assertEquals(0, keyguard.asked)
        assertEquals(listOf("answer:$PAGE", "start:${Intent.ACTION_DIAL}"), steps.log)
    }

    @Test
    fun aMissedPageOnlyHandsOff() = runBlocking {
        val keyguard = FakeKeyguard(isLocked = true, unlocks = true)
        val steps = Steps()
        assertTrue(answerAndHandOff(null, Handoff.Text(NUMBER).intent(true), keyguard, steps.answer, steps.start))
        assertEquals(listOf("start:${Intent.ACTION_SENDTO}"), steps.log)
    }

    // --- the answer path over the real alert engine and outbox ---

    private lateinit var db: PttDatabase
    private val notices = FakeNotices()
    private val service = FakeServiceControl()
    private val keys = SessionKeys()

    @Before
    fun setUp() {
        db = TestDb.inMemory(ApplicationProvider.getApplicationContext())
    }

    @After
    fun tearDown() {
        db.close()
    }

    private class Rig(val engine: AlertEngine, val repo: ActivePageRepository, val outbox: Outbox)

    private suspend fun TestScope.ringingCallPage(): Rig {
        val clock = VirtualClock { currentTime }
        // The outbox's send loop sits on a scheduler nobody advances, so queued rows stay put for the asserts.
        val parked = CoroutineScope(StandardTestDispatcher(TestCoroutineScheduler()))
        val outbox = Outbox(db.outboxDao(), FakePttApi(), Json, clock, { }, parked, Backoff(Random(1)))
        val repo = ActivePageRepository(db.activePageDao(), clock)
        val engine = AlertEngine(
            backgroundScope,
            FakeDevices().devices,
            notices,
            service,
            outbox,
            repo,
            keys,
            maxVolumeEnabled = { true },
            settings = { AlertSettings() },
            nowMs = { currentTime }
        )
        repo.start(PAGE, PageRole.RECEIVER, "session", SENDER, "urgent", "ringing", PageKind.CALL)
        keys.put(PAGE, ByteArray(32) { 1 })
        engine.start(IncomingPage(PAGE, "urgent", SENDER, "Mom", "session", PageKind.CALL))
        runCurrent()
        return Rig(engine, repo, outbox)
    }

    @Test
    fun anUnlockEnqueuesTheAnswerAndStopsTheAlertBeforeTheHandoffStarts() = runTest {
        val rig = ringingCallPage()
        val answerer = HandoffAnswerer(rig.engine)
        var queuedAtStart: List<OutboxKind>? = null
        var alertingAtStart: Boolean? = null
        val started = answerAndHandOff(
            PAGE,
            Handoff.Call(NUMBER).intent(canCall = true),
            FakeKeyguard(isLocked = true, unlocks = true),
            answerer::answerIfLive
        ) {
            queuedAtStart = runBlocking { db.outboxDao().all() }.map { row -> row.kind }
            alertingAtStart = rig.engine.isAlerting
        }
        assertTrue(started)
        assertEquals(listOf(OutboxKind.ANSWER), queuedAtStart)
        assertEquals(false, alertingAtStart)
        assertFalse(service.running)
        assertEquals(1, notices.count("clear:$PAGE"))
        // Until the server takes the answer, the row and key stay: a duplicate push is still this answered page.
        assertTrue(keys.has(PAGE))
        assertEquals("answered", rig.repo.current()?.state)
        // Accepted: a call page ends with its answer, so the row and the session key go.
        rig.outbox.drain()
        runCurrent()
        assertFalse(keys.has(PAGE))
        assertNull(rig.repo.current())
    }

    @Test
    fun anAcceptedAnswerToATalkPageKeepsItsRowAndKey() = runTest {
        val rig = ringingCallPage()
        rig.repo.start(PAGE, PageRole.RECEIVER, "session", SENDER, "urgent", "ringing", PageKind.TALK)
        rig.engine.answer(PAGE)
        rig.outbox.drain()
        runCurrent()
        assertTrue(keys.has(PAGE))
        assertEquals("answered", rig.repo.current()?.state)
    }

    @Test
    fun aPageThatIsMissedWhileTheUnlockIsUpIsNotAnsweredAndKeepsItsMissedNotice() = runTest {
        val rig = ringingCallPage()
        val answerer = HandoffAnswerer(rig.engine)
        var startedIntent = false
        val keyguard = FakeKeyguard(isLocked = true, unlocks = true) { rig.engine.miss(PAGE) }
        val started = answerAndHandOff(PAGE, Handoff.Call(NUMBER).intent(true), keyguard, answerer::answerIfLive) {
            startedIntent = true
        }
        assertFalse(started)
        assertFalse(startedIntent)
        assertEquals(emptyList<OutboxKind>(), db.outboxDao().all().map { it.kind })
        // The Missed notice stays (no clear after it), and its tap hands off from the receiver's roster.
        assertEquals("missed:$PAGE:Mom:call:$SENDER", notices.events.last())
        assertEquals(0, notices.count("clear:"))
    }

    @Test
    fun aCancelledUnlockLeavesThePageAlertingWithNothingQueued() = runTest {
        val rig = ringingCallPage()
        val answerer = HandoffAnswerer(rig.engine)
        var startedIntent = false
        val started = answerAndHandOff(
            PAGE,
            Handoff.Call(NUMBER).intent(canCall = true),
            FakeKeyguard(isLocked = true, unlocks = false),
            answerer::answerIfLive
        ) { startedIntent = true }
        assertFalse(started)
        assertFalse(startedIntent)
        assertTrue(rig.engine.isAlerting)
        assertTrue(service.running)
        assertEquals(emptyList<OutboxKind>(), db.outboxDao().all().map { it.kind })
        assertEquals(0, notices.count("clear:"))
        assertTrue(keys.has(PAGE))
        assertEquals("ringing", rig.repo.current()?.state)
    }
}
