package com.example.ptt.talk

import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isDialog
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.example.ptt.MainActivity
import com.example.ptt.R
import com.example.ptt.crypto.EnvelopePayload
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.OutboxKind
import com.example.ptt.data.RosterDao
import com.example.ptt.data.RosterEntity
import com.example.ptt.data.RosterRepository
import com.example.ptt.handoff.ChooserOptions
import com.example.ptt.handoff.PageStatusActivity
import com.example.ptt.handoff.PageStatusIntents
import com.example.ptt.net.CreatePageRequest
import com.example.ptt.setup.ADMIN_USER
import com.example.ptt.setup.ISSUED_AT
import com.example.ptt.setup.RosterSync
import com.example.ptt.setup.USER
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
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
import org.robolectric.Shadows.shadowOf

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class FamilyTest {
    @get:Rule
    val tmp = TemporaryFolder()

    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()
    private lateinit var h: SenderHarness
    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val pat = FamilyPerson(ADMIN_USER, "Pat")
    private val lee = FamilyPerson(LEE_USER, "Lee")

    @Before
    fun setUp() {
        h = SenderHarness(tmp.newFolder())
    }

    @After
    fun tearDown() {
        appScope.cancel()
        h.close()
    }

    private fun viewModel(sender: PageSender) = FamilyViewModel(h.f.rosters, h.f.tokens, sender, appScope)

    private suspend fun pageRows() = h.f.db.outboxDao().all().filter { it.kind == OutboxKind.PAGE }

    @Test
    fun theListHasEachOtherPersonOnceAndNotYourself() = runTest {
        val vm = with(h) { viewModel(rig().sender) }
        // Pat has two phones in the roster; this phone's own user (Sam) is not offered.
        assertEquals(setOf(pat, lee), vm.people.first()!!.toSet())
        assertEquals(2, vm.people.first()!!.size)
    }

    @Test
    fun aTapSendsALevelPageAndOpensTheOutgoingScreen() = runTest {
        val vm = with(h) { viewModel(rig().sender) }
        val events = CopyOnWriteArrayList<FamilyEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.page(pat, EnvelopePayload.LEVEL_URGENT)
        awaitEvents(events, 1)
        val open = events.single() as FamilyEvent.Open
        assertEquals("Pat", open.name)
        val request = Json.decodeFromString(CreatePageRequest.serializer(), pageRows().single().body)
        assertEquals(open.pageId, request.id)
        assertEquals(ADMIN_USER, request.to)
        assertEquals("urgent", request.level)
    }

    @Test
    fun aLivePageAsksBeforeItIsEnded() = runTest {
        val vm = with(h) { viewModel(rig().sender) }
        val events = CopyOnWriteArrayList<FamilyEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.page(pat, "normal")
        awaitEvents(events, 1)
        vm.page(lee, "urgent")
        awaitConfirm(vm)
        assertEquals(FamilyConfirm(lee, "urgent", "Pat"), vm.confirm.value)
        assertEquals(1, pageRows().size)
        vm.confirmEnd()
        awaitEvents(events, 2)
        assertNull(vm.confirm.value)
        assertEquals("Lee", (events[1] as FamilyEvent.Open).name)
        assertEquals(LEE_USER, h.f.activePage.current()?.peerUserId)
    }

    @Test
    fun aTapShowsTheChooserAndACallKeepsItsKindThroughTheQuestion() = runTest {
        h.holdPhones(mapOf(USER to "+15550100", ADMIN_USER to "+15550101"))
        val vm = with(h) { viewModel(rig().sender) }
        val events = CopyOnWriteArrayList<FamilyEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.choose(pat, "normal")
        poll { vm.chooser.value != null && sendFinished() }
        assertEquals(FamilyChooser(pat, "normal", ChooserOptions(call = true, text = true)), vm.chooser.value)
        vm.choose(lee, "normal")
        poll { vm.chooser.value?.person == lee && sendFinished() }
        assertEquals(ChooserOptions(call = false, text = false), vm.chooser.value?.options)
        vm.dismissChooser()
        assertNull(vm.chooser.value)
        assertTrue(pageRows().isEmpty())

        vm.page(lee, "normal")
        awaitEvents(events, 1)
        vm.page(pat, "normal", PageKind.CALL)
        awaitConfirm(vm)
        assertEquals(FamilyConfirm(pat, "normal", "Lee", PageKind.CALL), vm.confirm.value)
        vm.confirmEnd()
        awaitEvents(events, 2)
        val open = events[1] as FamilyEvent.Open
        assertEquals(PageKind.CALL, open.kind)
        assertEquals(PageKind.CALL, h.f.activePage.current()?.kind)
        val row = pageRows().single { it.pageId == open.pageId }
        assertEquals("call", Json.decodeFromString(CreatePageRequest.serializer(), row.body).kind)
    }

    @Test
    fun aTextIsSentLikeACallThroughTheQuestion() = runTest {
        h.holdPhones(mapOf(USER to "+15550100", ADMIN_USER to "+15550101"))
        val vm = with(h) { viewModel(rig().sender) }
        val events = CopyOnWriteArrayList<FamilyEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.page(pat, "urgent", PageKind.TEXT)
        awaitEvents(events, 1)
        // Sent at once (ADR 0025): the page only says "I sent you a text".
        val first = events.single() as FamilyEvent.Open
        assertEquals(FamilyEvent.Open(first.pageId, "Pat", PageKind.TEXT), first)
        val request = Json.decodeFromString(CreatePageRequest.serializer(), pageRows().single().body)
        assertEquals(first.pageId, request.id)
        assertEquals("text", request.kind)
        assertEquals("urgent", request.level)
        assertEquals(PageKind.TEXT, h.f.activePage.current()?.kind)

        // With that page live, a text at another level asks first, as a call does.
        vm.page(pat, "normal", PageKind.TEXT)
        awaitConfirm(vm)
        assertEquals(FamilyConfirm(pat, "normal", "Pat", PageKind.TEXT), vm.confirm.value)
        vm.confirmEnd()
        awaitEvents(events, 2)
        val second = events[1] as FamilyEvent.Open
        assertEquals(PageKind.TEXT, second.kind)
        assertEquals(second.pageId, h.f.activePage.current()?.pageId)
        val row = pageRows().single { it.pageId == second.pageId }
        assertEquals("text", Json.decodeFromString(CreatePageRequest.serializer(), row.body).kind)
    }

    @Test
    fun onlyTheLatestTapShowsTheChooserAndNotAfterItWasDismissed() = runTest {
        val dao = GatedRosterDao(h.f.db.rosterDao())
        val f = h.f
        val rosters = RosterRepository(dao, f.clock)
        val sync = RosterSync(f.api, rosters, f.contacts, f.settings, f.tokens, f.keyStore, f.clock)
        val vm = viewModel(h.rig(backgroundScope, sync = sync) { ISSUED_AT + currentTime }.sender)
        val leeChooser = FamilyChooser(lee, "urgent", ChooserOptions(call = false, text = false))

        // Two quick taps, the second person's lookup done first: the first one's late result must not win.
        vm.choose(pat, "normal")
        val patLookup = dao.awaitWaiter(0)
        vm.choose(lee, "urgent")
        val leeLookup = dao.awaitWaiter(1)
        leeLookup.complete(Unit)
        poll { vm.chooser.value != null }
        assertEquals(leeChooser, vm.chooser.value)
        patLookup.complete(Unit)
        poll { sendFinished() }
        assertEquals(leeChooser, vm.chooser.value)

        // Dismissed before the lookup is done: the chooser must not pop up later.
        vm.dismissChooser()
        vm.choose(pat, "normal")
        vm.dismissChooser()
        dao.awaitWaiter(2).complete(Unit)
        poll { sendFinished() }
        assertNull(vm.chooser.value)
    }

    /** The roster reads wait, one gate per read in the order they start, until the test lets each through. */
    private class GatedRosterDao(private val real: RosterDao) : RosterDao by real {
        private val waiters = CopyOnWriteArrayList<CompletableDeferred<Unit>>()

        override suspend fun get(): RosterEntity? {
            val gate = CompletableDeferred<Unit>()
            waiters += gate
            gate.await()
            return real.get()
        }

        /** The gate of the [index]th read, once it has started. */
        fun awaitWaiter(index: Int): CompletableDeferred<Unit> {
            val deadline = System.currentTimeMillis() + 10_000
            while (waiters.size <= index) {
                check(System.currentTimeMillis() < deadline) { "no read $index" }
                Thread.sleep(10)
            }
            return waiters[index]
        }
    }

    @Test
    fun aCallFromTheFamilyScreenOpensTheStatusScreen() {
        h.holdPhones(mapOf(USER to "+15550100", ADMIN_USER to "+15550101"))
        val rig = h.rig(appScope) { ISSUED_AT }
        val vm = viewModel(rig.sender)
        compose.runOnUiThread { compose.activity.setContent { FamilyContent(vm) { } } }
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Pat")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Page Pat").performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Call")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Text").assertIsEnabled()
        compose.onNodeWithText("Call").performClick()
        compose.waitUntil(5_000) { shadowOf(compose.activity).peekNextStartedActivity() != null }
        val started = shadowOf(compose.activity).nextStartedActivity
        assertEquals(PageStatusActivity::class.java.name, started.component?.className)
        assertEquals("Pat", started.getStringExtra(PageStatusIntents.EXTRA_NAME))
        assertEquals(PageKind.CALL, runBlocking { h.f.activePage.current() }!!.kind)
    }

    @Test
    fun aTextFromTheFamilyScreenOpensTheStatusScreen() {
        h.holdPhones(mapOf(USER to "+15550100", ADMIN_USER to "+15550101"))
        val rig = h.rig(appScope) { ISSUED_AT }
        val vm = viewModel(rig.sender)
        compose.runOnUiThread { compose.activity.setContent { FamilyContent(vm) { } } }
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Pat")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Urgent page to Pat").performClick()
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Text")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Text").assertIsEnabled().performClick()
        compose.waitUntil(5_000) { shadowOf(compose.activity).peekNextStartedActivity() != null }
        val started = shadowOf(compose.activity).nextStartedActivity
        assertEquals(PageStatusActivity::class.java.name, started.component?.className)
        assertEquals("Pat", started.getStringExtra(PageStatusIntents.EXTRA_NAME))
        assertNull(vm.chooser.value)
        val active = runBlocking { h.f.activePage.current() }!!
        assertEquals(PageKind.TEXT, active.kind)
        assertEquals("urgent", active.level)
    }

    @Test
    fun aPersonWithNoPhonesIsSaidSo() = runTest {
        val vm = with(h) { viewModel(rig().sender) }
        val events = CopyOnWriteArrayList<FamilyEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.page(FamilyPerson("99999999-9999-4999-8999-999999999999", "Ghost"), "normal")
        awaitEvents(events, 1)
        assertEquals(FamilyEvent.Message(R.string.family_no_phones, "Ghost"), events.single())
        assertTrue(pageRows().isEmpty())
    }

    @Test
    fun theButtonsSendTheRightLevelAndOpenTheOutgoingIntent() {
        val rig = h.rig(appScope) { ISSUED_AT }
        val vm = viewModel(rig.sender)
        compose.runOnUiThread { compose.activity.setContent { FamilyContent(vm) { } } }
        compose.waitUntil(5_000) {
            compose.onAllNodes(hasText("Lee")).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithContentDescription("Urgent page to Lee").performClick()
        // The chooser first: Lee has no number, so only Talk works.
        compose.waitUntil(5_000) { compose.onAllNodes(hasText("Talk")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Call").assertIsNotEnabled()
        compose.onNodeWithText("Text").assertIsNotEnabled()
        compose.onNodeWithText("Talk").performClick()
        compose.waitUntil(5_000) { shadowOf(compose.activity).peekNextStartedActivity() != null }
        val started = shadowOf(compose.activity).nextStartedActivity
        assertEquals(TalkActivity::class.java.name, started.component?.className)
        assertEquals(TalkIntents.MODE_OUTGOING, started.getStringExtra(TalkIntents.EXTRA_MODE))
        assertEquals("Lee", started.getStringExtra(TalkIntents.EXTRA_CALLER_NAME))
        val pageId = started.getStringExtra(TalkIntents.EXTRA_PAGE_ID)
        val row = runBlocking { h.f.activePage.current() }!!
        assertEquals(pageId, row.pageId)
        assertEquals("urgent", row.level)
        assertEquals(LEE_USER, row.peerUserId)
    }

    @Test
    fun theConfirmationDialogEndsOrKeepsTheCurrentPage() {
        var confirmed = 0
        var dismissed = 0
        compose.runOnUiThread {
            compose.activity.setContent {
                FamilyScreen(
                    listOf(pat),
                    FamilyConfirm(pat, "normal", "Mom"),
                    null,
                    { _, _ -> },
                    { confirmed++ },
                    { dismissed++ },
                    { }
                )
            }
        }
        compose.onNodeWithText("End the current page with Mom?").assertExists()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("End it and page").performClick()
        assertEquals(1, dismissed)
        assertEquals(1, confirmed)
    }

    @Test
    fun theSendEntryPointShowsTheChooserAndItsOtherStatesInTheSameDialogCard() {
        var ui by mutableStateOf<SendUi>(SendUi.Choose(ChooserOptions(call = false, text = false)))
        val request = SendRequest(ADMIN_USER, "urgent", "Pat")
        compose.runOnUiThread {
            compose.activity.setContent { SendScreen(ui, request, {}, {}, {}) }
        }
        // Over the home screen too, the chooser is a card in a dialog (with its scrim), like the Family screen's.
        compose.onNodeWithText("Urgent page to Pat").assert(hasAnyAncestor(isDialog()))
        compose.onNodeWithText("Talk").assert(hasAnyAncestor(isDialog()))
        ui = SendUi.Failed(R.string.family_no_phones, "Pat")
        compose.onNodeWithText("No phones for Pat.").assert(hasAnyAncestor(isDialog()))
        compose.onNodeWithText("Close").assert(hasAnyAncestor(isDialog()))
    }

    @Test
    fun anEmptyFamilySaysSo() {
        compose.runOnUiThread {
            compose.activity.setContent { FamilyScreen(emptyList(), null, null, { _, _ -> }, {}, {}, {}) }
        }
        compose.onNodeWithText("No one else is in the family yet.", substring = true).assertExists()
    }

    /**
     * The send runs on a real dispatcher: poll briefly instead of advancing virtual time. A result is also the
     * cue for the next tap, but the view model sends the event (or sets the question) before it accepts taps
     * again, so each wait ends only once the send has finished.
     */
    private fun awaitEvents(events: List<FamilyEvent>, count: Int) = poll { events.size >= count && sendFinished() }

    private fun awaitConfirm(vm: FamilyViewModel) = poll { vm.confirm.value != null && sendFinished() }

    /** Only the view model's sends may run on appScope here: a test that also does rig(appScope) would never finish. */
    private fun sendFinished() = appScope.coroutineContext.job.children.none { it.isActive }

    private fun poll(condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 10_000
        while (!condition()) {
            check(System.currentTimeMillis() < deadline) { "timed out" }
            Thread.sleep(10)
        }
    }

    @Test
    fun aMissingRosterIsNotAnEmptyFamily() = runTest {
        val vm = with(h) { viewModel(rig().sender) }
        h.f.rosters.clear()
        assertNull(vm.people.first())
    }
}
