package com.example.ptt.handoff

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import com.example.ptt.R
import com.example.ptt.alert.AlertEngine
import com.example.ptt.alert.FakeDevices
import com.example.ptt.alert.FakeNotices
import com.example.ptt.alert.FakeServiceControl
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.ActivePageRepository
import com.example.ptt.data.PageRole
import com.example.ptt.data.PttDatabase
import com.example.ptt.data.TestDb
import com.example.ptt.outbox.Backoff
import com.example.ptt.outbox.FakePttApi
import com.example.ptt.outbox.Outbox
import com.example.ptt.outbox.VirtualClock
import com.example.ptt.push.PageEvent
import com.example.ptt.push.SessionKeys
import com.example.ptt.talk.SendProgress
import kotlin.random.Random
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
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
import org.robolectric.Shadows.shadowOf

private const val PAGE = "11111111-1111-4111-8111-111111111111"
private const val PEER = "33333333-3333-4333-8333-333333333333"

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class PageStatusViewModelTest {
    private val app: Application = ApplicationProvider.getApplicationContext()
    private lateinit var db: PttDatabase
    private val notices = FakeNotices()
    private val keys = SessionKeys()
    private val api = FakePttApi()
    private val events = MutableSharedFlow<PageEvent>(extraBufferCapacity = 8)

    @Before
    fun setUp() {
        db = TestDb.inMemory(app)
        Dispatchers.setMain(UnconfinedTestDispatcher())
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        db.close()
    }

    private class Rig(val vm: PageStatusViewModel, val repo: ActivePageRepository)

    private fun TestScope.rig(): Rig {
        val clock = VirtualClock { currentTime }
        val outbox = Outbox(db.outboxDao(), api, Json, clock, { }, backgroundScope, Backoff(Random(1)))
        val repo = ActivePageRepository(db.activePageDao(), clock)
        val engine = AlertEngine(
            backgroundScope,
            FakeDevices().devices,
            notices,
            FakeServiceControl(),
            outbox,
            repo,
            keys
        )
        return Rig(PageStatusViewModel(repo, outbox, engine, notices, keys, events, backgroundScope, clock), repo)
    }

    private suspend fun Rig.callRow(state: String = "sending", kind: PageKind = PageKind.CALL) =
        repo.start(PAGE, PageRole.SENDER, "session-1", PEER, "normal", state, kind)

    private val Rig.ui get() = vm.ui.value

    @Test
    fun eachRowStateIsShownForwardOnly() = runTest {
        val rig = rig()
        rig.callRow()
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        assertEquals(PageStatusUi("Mom", PageKind.CALL, SendProgress.SENDING), rig.ui)
        assertEquals(R.string.talk_end, rig.ui.endLabel())
        for ((state, progress) in listOf(
            "not_delivered" to SendProgress.NOT_DELIVERED,
            "delivered" to SendProgress.DELIVERED,
            "acknowledged" to SendProgress.ACKNOWLEDGED,
            "delivered" to SendProgress.ACKNOWLEDGED,
            "failed" to SendProgress.FAILED
        )) {
            rig.repo.updateState(PAGE, state)
            runCurrent()
            assertEquals(state, progress, rig.ui.progress)
        }
        assertEquals(R.string.talk_close, rig.ui.endLabel())
        // A lost page stays on screen until End (Close): it is not closed for the user.
        advanceTimeBy(PageStatusViewModel.GONE_GRACE_MS * 2)
        assertFalse(rig.ui.done)
        assertFalse(rig.ui.answered)
    }

    @Test
    fun aTextPageSaysSo() = runTest {
        val rig = rig()
        rig.callRow("delivered", PageKind.TEXT)
        rig.vm.show(PAGE, null)
        runCurrent()
        assertEquals(PageKind.TEXT, rig.ui.kind)
        assertEquals(SendProgress.DELIVERED, rig.ui.progress)
    }

    @Test
    fun noAnswerFromThePushThatDeletesTheRowStays() = runTest {
        val rig = rig()
        rig.callRow("delivered")
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        // The dispatcher deletes the row of a missed page, then publishes the event.
        rig.repo.end(PAGE)
        runCurrent()
        events.tryEmit(PageEvent.State(PAGE, "missed"))
        runCurrent()
        advanceTimeBy(PageStatusViewModel.GONE_GRACE_MS * 2)
        assertEquals(SendProgress.NO_ANSWER, rig.ui.progress)
        assertFalse(rig.ui.done)
    }

    @Test
    fun anAnswerShowsThenCloses() = runTest {
        for (rowFirst in listOf(true, false)) {
            val rig = rig()
            rig.callRow("acknowledged")
            rig.vm.show(PAGE, "Mom")
            runCurrent()
            if (rowFirst) {
                // The dispatcher marks the row answered, then ends it (the server ended the page), then tells.
                rig.repo.updateState(PAGE, "answered")
                rig.repo.end(PAGE)
                runCurrent()
                events.tryEmit(PageEvent.Answered(PAGE))
            } else {
                // The row's last states may be coalesced away: only its going, then the event.
                rig.repo.end(PAGE)
                runCurrent()
                events.tryEmit(PageEvent.Answered(PAGE))
            }
            runCurrent()
            assertTrue(rig.ui.answered)
            assertEquals(SendProgress.ANSWERED, rig.ui.progress)
            // The page is over: nothing to end, only a screen to close.
            assertEquals(R.string.talk_close, rig.ui.endLabel())
            assertFalse(rig.ui.done)
            advanceTimeBy(PageStatusViewModel.ANSWERED_CLOSE_MS - 100)
            assertFalse("shown for a moment", rig.ui.done)
            advanceTimeBy(200)
            assertTrue(rig.ui.done)
            assertTrue(rig.ui.answered)
        }
    }

    @Test
    fun aRowThatGoesWithoutAnAnswerCloses() = runTest {
        val rig = rig()
        rig.callRow("delivered")
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        rig.repo.end(PAGE)
        runCurrent()
        assertFalse("waits for the push that says why", rig.ui.done)
        advanceTimeBy(PageStatusViewModel.GONE_GRACE_MS + 1)
        assertTrue(rig.ui.done)
        assertFalse(rig.ui.answered)
    }

    @Test
    fun aPageWithNoRowClosesAtOnce() = runTest {
        val rig = rig()
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        assertTrue(rig.ui.done)
    }

    @Test
    fun endCancelsAndForgetsThePageWithoutAnyTalkSession() = runTest {
        val rig = rig()
        rig.callRow("delivered")
        keys.put(PAGE, ByteArray(32))
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        rig.vm.end()
        rig.vm.end()
        runCurrent()
        assertTrue(rig.ui.done)
        // Once, through the outbox (sent at once here).
        assertEquals(listOf("cancel:$PAGE"), api.calls)
        assertNull(rig.repo.current())
        assertNull(keys.get(PAGE))
        assertTrue(notices.events.contains("clear:$PAGE"))
        // No talk service and no WebSocket: nothing was started.
        assertNull(shadowOf(app).nextStartedService)
    }

    @Test
    fun endOfALostPageSendsNoCancel() = runTest {
        val rig = rig()
        rig.callRow("failed")
        rig.vm.show(PAGE, "Mom")
        runCurrent()
        rig.vm.end()
        runCurrent()
        assertTrue(rig.ui.done)
        assertTrue(api.calls.isEmpty())
        assertTrue(db.outboxDao().all().isEmpty())
        assertNull(rig.repo.current())
    }

    @Test
    fun theAnswerReadsAsACallOrAText() = runBlocking {
        val (call, callNameless) = answeredText(PageKind.CALL)
        assertEquals("Mom is calling you", app.getString(call, "Mom"))
        assertEquals(app.getString(R.string.sender_calling_you_unknown), app.getString(callNameless))
        val (text, _) = answeredText(PageKind.TEXT)
        assertEquals("Mom opened your text", app.getString(text, "Mom"))
    }
}
