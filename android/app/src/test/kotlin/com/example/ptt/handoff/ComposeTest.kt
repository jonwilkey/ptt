package com.example.ptt.handoff

import android.app.Application
import android.content.ComponentName
import android.content.pm.ActivityInfo
import androidx.test.core.app.ApplicationProvider
import com.example.ptt.MainActivity
import com.example.ptt.R
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.OutboxKind
import com.example.ptt.net.CreatePageRequest
import com.example.ptt.setup.ADMIN_USER
import com.example.ptt.setup.USER
import com.example.ptt.talk.LEE_USER
import com.example.ptt.talk.PageSender
import com.example.ptt.talk.SELF
import com.example.ptt.talk.SendRequest
import com.example.ptt.talk.SendResult
import com.example.ptt.talk.SenderHarness
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import org.junit.After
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
import org.robolectric.Shadows.shadowOf

private const val TEST_TIMEOUT_MS = 60_000L
private const val SELF_PHONE = "+15550100"
private const val PAT_PHONE = "+15550101"
private val PAT_NORMAL = SendRequest(ADMIN_USER, "normal", "Pat")
private val LEE_NORMAL = SendRequest(LEE_USER, "normal", "Lee")

/** A [SmsSender] that records what it was asked to send and answers [result], after [gate] if one is set. */
class FakeSms(@Volatile var result: SmsResult = SmsResult.Sent) : SmsSender {
    val sent = CopyOnWriteArrayList<Pair<String, String>>()

    @Volatile
    var gate: CompletableDeferred<Unit>? = null

    override suspend fun send(number: String, text: String): SmsResult {
        sent.add(number to text)
        gate?.await()
        return result
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class ComposeTest {
    @get:Rule
    val tmp = TemporaryFolder()
    private val app: Application = ApplicationProvider.getApplicationContext()
    private lateinit var h: SenderHarness
    private val sms = FakeSms()
    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @Before
    fun setUp() {
        h = SenderHarness(tmp.newFolder())
        h.holdPhones(mapOf(USER to SELF_PHONE, ADMIN_USER to PAT_PHONE))
    }

    @After
    fun tearDown() {
        appScope.cancel()
        h.close()
    }

    private class Screen(val vm: ComposeViewModel, val events: MutableList<ComposeEvent>)

    private fun TestScope.screen(sender: PageSender, request: SendRequest = PAT_NORMAL): Screen {
        val vm = ComposeViewModel(sms, sender, h.f.sync, h.f.activePage, app, appScope)
        val events = CopyOnWriteArrayList<ComposeEvent>()
        backgroundScope.launch(Dispatchers.Unconfined) { vm.events.toList(events) }
        vm.open(request)
        return Screen(vm, events)
    }

    private suspend fun pageRows() = h.f.db.outboxDao().all().filter { it.kind == OutboxKind.PAGE }

    private fun poll(condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 10_000
        while (!condition()) {
            check(System.currentTimeMillis() < deadline) { "timed out" }
            Thread.sleep(10)
        }
    }

    /** Waits for the send under way to stop: done, asking, or showing an error. */
    private fun settle(s: Screen) = poll { !s.vm.ui.value.sending }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun aSentTextPostsATextPageAndOpensTheStatusScreen() = runTest {
        val s = with(h) { screen(rig().sender) }
        assertEquals(ComposeUi("Pat", "normal"), s.vm.ui.value)
        s.vm.edit("On my way")
        s.vm.send()
        poll { s.events.isNotEmpty() }
        assertEquals(listOf(PAT_PHONE to "On my way"), sms.sent)
        val row = pageRows().single()
        val request = Json.decodeFromString(CreatePageRequest.serializer(), row.body)
        assertEquals("text", request.kind)
        assertEquals("normal", request.level)
        val active = h.f.activePage.current()!!
        assertEquals(PageKind.TEXT, active.kind)
        assertEquals(ADMIN_USER, active.peerUserId)
        val started = shadowOf(app).nextStartedActivity
        assertEquals(PageStatusActivity::class.java.name, started.component?.className)
        assertEquals(active.pageId, started.getStringExtra(PageStatusIntents.EXTRA_PAGE_ID))
        assertEquals("Pat", started.getStringExtra(PageStatusIntents.EXTRA_NAME))
        assertEquals(listOf<ComposeEvent>(ComposeEvent.Close), s.events)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun aFailedSmsShowsTheErrorKeepsTheTextAndPostsNoPage() = runTest {
        sms.result = SmsResult.Failed("no mobile service")
        val s = with(h) { screen(rig().sender) }
        s.vm.edit("On my way")
        s.vm.send()
        poll { sms.sent.isNotEmpty() }
        settle(s)
        val ui = s.vm.ui.value
        assertEquals("On my way", ui.text)
        assertFalse(ui.sent)
        assertEquals(app.getString(R.string.compose_sms_failed, "no mobile service"), ui.error)
        assertTrue(pageRows().isEmpty())
        assertNull(h.f.activePage.current())
        assertTrue(s.events.isEmpty())
        // Missing permission points to the setup checklist instead.
        sms.result = SmsResult.Failed(SmsSender.NO_PERMISSION)
        s.vm.send()
        poll { sms.sent.size == 2 }
        settle(s)
        assertEquals(app.getString(R.string.compose_no_permission), s.vm.ui.value.error)
        assertTrue(pageRows().isEmpty())
        // The SMS goes through on a later try: now the page is sent.
        sms.result = SmsResult.Sent
        s.vm.send()
        poll { s.events.isNotEmpty() }
        assertEquals(3, sms.sent.size)
        assertEquals(1, pageRows().size)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun aDoubleSendSendsOneSmsAndABlankMessageNone() = runTest {
        val s = with(h) { screen(rig().sender) }
        s.vm.edit("   ")
        s.vm.send()
        Thread.sleep(100)
        assertTrue(sms.sent.isEmpty())
        assertFalse(s.vm.ui.value.sending)
        val gate = CompletableDeferred<Unit>().also { sms.gate = it }
        s.vm.edit("Call me")
        s.vm.send()
        poll { sms.sent.isNotEmpty() }
        assertTrue(s.vm.ui.value.sending)
        s.vm.send()
        // Not editable while sending.
        s.vm.edit("Something else")
        assertEquals("Call me", s.vm.ui.value.text)
        gate.complete(Unit)
        poll { s.events.isNotEmpty() }
        s.vm.send()
        Thread.sleep(100)
        assertEquals(1, sms.sent.size)
        assertEquals(1, pageRows().size)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun noNumberForThePersonIsAnErrorAndNoSms() = runTest {
        val s = with(h) { screen(rig().sender, LEE_NORMAL) }
        s.vm.edit("Hello")
        s.vm.send()
        poll { s.vm.ui.value.error != null }
        assertEquals(app.getString(R.string.compose_no_number), s.vm.ui.value.error)
        assertEquals("Hello", s.vm.ui.value.text)
        assertTrue(sms.sent.isEmpty())
        assertTrue(pageRows().isEmpty())
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun anotherLivePageIsAskedAboutAfterTheSmsAndConfirmSendsOnlyThePage() = runTest {
        val rig = with(h) { rig() }
        assertTrue(rig.sender.send(LEE_USER, "normal") is SendResult.Sent)
        val s = screen(rig.sender)
        s.vm.edit("Running late")
        s.vm.send()
        poll { s.vm.confirm.value != null }
        assertEquals(ComposeViewModel.EndQuestion("Lee"), s.vm.confirm.value)
        assertEquals(1, sms.sent.size)
        assertTrue(s.vm.ui.value.sent)
        assertEquals("", s.vm.ui.value.text)
        // Send does nothing while the question is up.
        s.vm.send()
        s.vm.confirmEnd()
        poll { s.events.isNotEmpty() }
        assertEquals(1, sms.sent.size)
        val active = h.f.activePage.current()!!
        assertEquals(PageKind.TEXT, active.kind)
        assertEquals(ADMIN_USER, active.peerUserId)
        assertEquals(PageStatusActivity::class.java.name, shadowOf(app).nextStartedActivity.component?.className)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun dismissingTheQuestionKeepsTheLivePageAndTheScreenUntilCancel() = runTest {
        val rig = with(h) { rig() }
        val talk = (rig.sender.send(LEE_USER, "normal") as SendResult.Sent).pageId
        val s = screen(rig.sender)
        s.vm.edit("Running late")
        s.vm.send()
        poll { s.vm.confirm.value != null }
        s.vm.dismissConfirm()
        Thread.sleep(100)
        // Still open, offering "Send the page" (the SMS has gone); nothing more was sent.
        assertNull(s.vm.confirm.value)
        assertTrue(s.events.isEmpty())
        assertTrue(s.vm.ui.value.sent)
        assertFalse(s.vm.ui.value.sending)
        assertEquals(1, sms.sent.size)
        assertEquals(talk, h.f.activePage.current()!!.pageId)
        assertEquals(1, pageRows().size)
        assertNull(shadowOf(app).nextStartedActivity)
        s.vm.close()
        poll { s.events.isNotEmpty() }
        assertEquals(talk, h.f.activePage.current()!!.pageId)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun cancelOrBackWhileSendingIsIgnoredSoTheOutcomeIsShown() = runTest {
        val rig = with(h) { rig() }
        rig.sender.send(LEE_USER, "normal")
        val s = screen(rig.sender)
        val gate = CompletableDeferred<Unit>().also { sms.gate = it }
        s.vm.edit("Running late")
        s.vm.send()
        poll { sms.sent.isNotEmpty() }
        s.vm.close()
        gate.complete(Unit)
        // The End question still reaches a screen that is still open.
        poll { s.vm.confirm.value != null }
        assertTrue(s.events.isEmpty())
        s.vm.confirmEnd()
        poll { s.events.isNotEmpty() }
        assertEquals(PageKind.TEXT, h.f.activePage.current()!!.kind)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun anUnconfirmedSmsSaysSoAndClearsTheTextSoItIsNotResentByAccident() = runTest {
        sms.result = SmsResult.Failed(SmsSender.TIMEOUT)
        val s = with(h) { screen(rig().sender) }
        s.vm.edit("On my way")
        s.vm.send()
        poll { sms.sent.isNotEmpty() }
        settle(s)
        val ui = s.vm.ui.value
        assertEquals(app.getString(R.string.compose_sms_unconfirmed), ui.error)
        assertEquals("", ui.text)
        assertFalse(ui.sent)
        // A second Send does nothing until a message is written again.
        s.vm.send()
        Thread.sleep(100)
        assertEquals(1, sms.sent.size)
        assertTrue(pageRows().isEmpty())
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun theSameTextPageLiveIsOpenedNotAskedAbout() = runTest {
        val rig = with(h) { rig() }
        val first = screen(rig.sender)
        first.vm.edit("One")
        first.vm.send()
        poll { first.events.isNotEmpty() }
        val pageId = h.f.activePage.current()!!.pageId
        shadowOf(app).nextStartedActivity
        val second = screen(rig.sender)
        second.vm.edit("Two")
        second.vm.send()
        poll { second.events.isNotEmpty() }
        assertNull(second.vm.confirm.value)
        assertEquals(2, sms.sent.size)
        assertEquals(1, pageRows().size)
        assertEquals(pageId, shadowOf(app).nextStartedActivity.getStringExtra(PageStatusIntents.EXTRA_PAGE_ID))
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun aPageFailureAfterTheSmsRetriesOnlyThePage() = runTest {
        val s = with(h) { screen(rig().sender) }
        h.f.tokens.clear()
        s.vm.edit("Hi")
        s.vm.send()
        poll { s.vm.ui.value.error != null }
        val ui = s.vm.ui.value
        assertTrue(ui.sent)
        assertEquals("", ui.text)
        assertEquals(
            app.getString(R.string.compose_page_failed, app.getString(R.string.send_not_ready)),
            ui.error
        )
        assertTrue(pageRows().isEmpty())
        h.f.tokens.save(SELF, "device-token")
        s.vm.send()
        poll { s.events.isNotEmpty() }
        assertEquals(1, sms.sent.size)
        assertEquals(1, pageRows().size)
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun anOutdatedAppOpensTheUpdateRequiredHomeAfterTheSms() = runTest {
        h.updateRequired = true
        val s = with(h) { screen(rig().sender) }
        s.vm.edit("Hi")
        s.vm.send()
        poll { s.events.isNotEmpty() }
        assertEquals(MainActivity::class.java.name, shadowOf(app).nextStartedActivity.component?.className)
        assertTrue(pageRows().isEmpty())
    }

    @Test(timeout = TEST_TIMEOUT_MS)
    fun theTextNeverReachesTheOutboxTheActivePageOrTheRequest() = runTest {
        val marker = "MARKER-7f3c-composed-text-never-stored"
        val s = with(h) { screen(rig().sender) }
        s.vm.edit(marker)
        assertFalse(s.vm.ui.value.toString().contains(marker))
        assertFalse(s.vm.ui.value.toString().contains("MARKER"))
        s.vm.send()
        poll { s.events.isNotEmpty() }
        assertEquals(marker, sms.sent.single().second)
        // Read before the outbox sends (and deletes) its row.
        val rows = h.f.db.outboxDao().all()
        assertTrue(rows.isNotEmpty())
        rows.forEach { assertFalse(it.toString().contains("MARKER")) }
        val active = h.f.activePage.current()!!
        assertFalse(active.toString().contains("MARKER"))
        runCurrent()
        assertEquals(1, h.api.pageRequests.size)
        h.api.pageRequests.forEach {
            assertFalse(Json.encodeToString(CreatePageRequest.serializer(), it).contains("MARKER"))
        }
        // Nor is it kept in the view model once sent.
        assertFalse(s.vm.ui.value.text.contains("MARKER"))
    }

    @Test
    fun theUiNeverPrintsTheText() {
        val ui = ComposeUi("Pat", "normal", text = "secret words")
        assertFalse(ui.toString().contains("secret"))
        assertTrue(ui.toString().contains("12 chars"))
    }

    @Test
    fun theComposeActivityIsNotExportedNotInRecentsAndNeverOverTheLockScreen() {
        val info = app.packageManager.getActivityInfo(ComponentName(app, ComposeActivity::class.java), 0)
        assertFalse(info.exported)
        assertTrue(info.flags and ActivityInfo.FLAG_EXCLUDE_FROM_RECENTS != 0)
        val declaration = java.io.File("src/main/AndroidManifest.xml").readText()
            .substringAfter("android:name=\".handoff.ComposeActivity\"").substringBefore("/>")
        assertFalse(declaration.contains("showWhenLocked"))
        val intent = ComposeIntents.intent(app, ADMIN_USER, "urgent", "Pat")
        assertEquals(SendRequest(ADMIN_USER, "urgent", "Pat"), ComposeIntents.request(intent))
        val unnamed = ComposeIntents.intent(app, ADMIN_USER, "urgent", null)
        assertEquals(SendRequest(ADMIN_USER, "urgent", null), ComposeIntents.request(unnamed))
    }
}
