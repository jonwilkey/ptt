package com.example.ptt.alert

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Intent
import androidx.test.core.app.ApplicationProvider
import com.example.ptt.crypto.PageKind
import com.example.ptt.handoff.HandoffActivity
import com.example.ptt.handoff.HandoffIntents
import com.example.ptt.talk.TalkActivity
import com.example.ptt.talk.TalkIntents
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

private const val PAGE = "66666666-6666-4666-8666-666666666666"

@RunWith(RobolectricTestRunner::class)
class PageNotifierTest {
    private val app: Application = ApplicationProvider.getApplicationContext()
    private val manager = app.getSystemService(NotificationManager::class.java)
    private lateinit var notifier: PageNotifier

    private val normal = IncomingPage(PAGE, "normal", "user", "Mom")
    private val urgent = IncomingPage(PAGE, "urgent", "user", "Mom")

    @Before
    fun setUp() {
        AlertChannels.create(app)
        notifier = PageNotifier(app)
    }

    private fun posted(): Notification = shadowOf(manager).getNotification(PAGE, PageNotifier.PAGE_NOTIFICATION_ID)

    private fun Notification.title() = extras.getString(Notification.EXTRA_TITLE)

    private fun Notification.text() = extras.getString(Notification.EXTRA_TEXT)

    // --- channels ---

    @Test
    fun theFourChannelsExistWithTheirIds() {
        val ids = manager.notificationChannels.map { it.id }.toSet()
        assertEquals(
            setOf("page_normal_v2", "page_urgent_v2", "page_status", "page_quiet", "alert_service", "app_update"),
            ids
        )
        // Creating them again (every app start, and the service) changes nothing.
        AlertChannels.create(app)
        assertEquals(6, manager.notificationChannels.size)
    }

    @Test
    fun normalChannelIsSilentHighImportanceAndPublicOnTheLockScreen() {
        val channel = manager.getNotificationChannel(AlertChannels.PAGE_NORMAL)
        assertEquals("page_normal_v2", channel.id)
        assertEquals(NotificationManager.IMPORTANCE_HIGH, channel.importance)
        assertFalse(channel.canBypassDnd())
        // The engine plays the chosen sound and vibration itself; a channel's are frozen at creation.
        assertNull(channel.sound)
        assertFalse(channel.shouldVibrate())
        assertFalse(channel.canShowBadge())
        assertEquals(Notification.VISIBILITY_PUBLIC, channel.lockscreenVisibility)
    }

    @Test
    fun urgentChannelIsSilentButBypassesDoNotDisturb() {
        val channel = manager.getNotificationChannel(AlertChannels.PAGE_URGENT)
        assertEquals("page_urgent_v2", channel.id)
        assertEquals(NotificationManager.IMPORTANCE_HIGH, channel.importance)
        assertTrue(channel.canBypassDnd())
        assertNull(channel.sound)
        assertFalse(channel.shouldVibrate())
        assertFalse(channel.canShowBadge())
        assertEquals(Notification.VISIBILITY_PUBLIC, channel.lockscreenVisibility)
    }

    @Test
    fun theOldPageChannelsAreDeletedOnCreate() {
        for (id in listOf("page_normal", "page_urgent")) {
            manager.createNotificationChannel(NotificationChannel(id, "old", NotificationManager.IMPORTANCE_HIGH))
        }
        AlertChannels.create(app)
        val ids = manager.notificationChannels.map { it.id }.toSet()
        assertFalse("page_normal" in ids)
        assertFalse("page_urgent" in ids)
        assertTrue("page_normal_v2" in ids && "page_urgent_v2" in ids)
    }

    @Test
    fun statusChannelIsDefaultImportanceAndQuietChannelIsSilent() {
        assertEquals(
            NotificationManager.IMPORTANCE_DEFAULT,
            manager.getNotificationChannel(AlertChannels.STATUS).importance
        )
        val quiet = manager.getNotificationChannel(AlertChannels.QUIET)
        assertEquals(NotificationManager.IMPORTANCE_LOW, quiet.importance)
        assertNull(quiet.sound)
        assertFalse(quiet.shouldVibrate())
        assertEquals(Notification.VISIBILITY_PUBLIC, quiet.lockscreenVisibility)
    }

    // --- incoming-page notifications ---

    @Test
    fun aNormalPageShowsTheCallerAndLevelAndAnswersOnTap() {
        notifier.incoming(normal, alerting = true)
        val n = posted()
        assertEquals(AlertChannels.PAGE_NORMAL, n.channelId)
        assertEquals("Mom is paging you", n.title())
        assertEquals("Page. Tap to answer.", n.text())
        assertEquals(Notification.VISIBILITY_PUBLIC, n.visibility)
        assertNull(n.fullScreenIntent)
        val tap = shadowOf(n.contentIntent).savedIntent
        assertEquals(TalkActivity::class.java.name, tap.component?.className)
        assertEquals(PAGE, tap.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        assertEquals(TalkIntents.MODE_ANSWER, tap.getStringExtra(TalkIntents.EXTRA_MODE))
        assertEquals("Mom", tap.getStringExtra(TalkIntents.EXTRA_CALLER_NAME))
    }

    @Test
    fun theAcknowledgedActionTargetsTheReceiverWithThePageId() {
        notifier.incoming(normal, alerting = true)
        val action = posted().actions.single()
        assertEquals("Acknowledged", action.title.toString())
        val intent = shadowOf(action.actionIntent).savedIntent
        assertEquals(AlertActionReceiver::class.java.name, intent.component?.className)
        assertEquals(AlertActionReceiver.ACTION_ACKNOWLEDGE, intent.action)
        assertEquals(PAGE, intent.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        assertTrue(shadowOf(action.actionIntent).isBroadcast)
    }

    @Test
    fun anUrgentPageHasAFullScreenIntentToTheIncomingScreenAndATapThatAnswers() {
        notifier.incoming(urgent, alerting = true)
        val n = posted()
        assertEquals(AlertChannels.PAGE_URGENT, n.channelId)
        assertEquals("Mom: urgent page", n.title())
        assertEquals("Urgent page. Tap to answer.", n.text())
        val fullScreen = shadowOf(n.fullScreenIntent).savedIntent
        assertEquals(TalkActivity::class.java.name, fullScreen.component?.className)
        assertEquals(TalkIntents.MODE_INCOMING, fullScreen.getStringExtra(TalkIntents.EXTRA_MODE))
        assertEquals(PAGE, fullScreen.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        val tap = shadowOf(n.contentIntent).savedIntent
        assertEquals(TalkIntents.MODE_ANSWER, tap.getStringExtra(TalkIntents.EXTRA_MODE))
        assertEquals(1, n.actions.size)
    }

    @Test
    fun aQuietNotificationIsSilentStillAnswerableAndHasNoAcknowledgeAction() {
        notifier.incoming(urgent, alerting = false, acknowledgedElsewhere = true)
        val n = posted()
        assertEquals(AlertChannels.QUIET, n.channelId)
        assertEquals("Acknowledged on another phone. Tap to answer.", n.text())
        assertNull(n.fullScreenIntent)
        assertNull(n.actions)
        val tap = shadowOf(n.contentIntent).savedIntent
        assertEquals(TalkIntents.MODE_ANSWER, tap.getStringExtra(TalkIntents.EXTRA_MODE))
        // Acknowledging here replaces the same notification with the "here" wording.
        notifier.acknowledged(normal)
        assertEquals("Acknowledged. Tap to answer.", posted().text())
        assertEquals(1, shadowOf(manager).allNotifications.size)
    }

    @Test
    fun anUnnamedCallerIsSomeone() {
        notifier.incoming(IncomingPage(PAGE, "normal", "user", null), alerting = true)
        assertEquals("Someone is paging you", posted().title())
    }

    // --- replacement notifications ---

    @Test
    fun cancelledAndAnsweredElsewhereReplaceThePageNotificationAndDismissThemselves() {
        notifier.incoming(normal, alerting = true)
        notifier.cancelled(PAGE)
        var n = posted()
        assertEquals("Page cancelled", n.title())
        assertEquals(AlertChannels.STATUS, n.channelId)
        assertEquals(PageNotifier.SHORT_LIVED_MS, n.timeoutAfter)
        assertEquals(1, shadowOf(manager).allNotifications.size)
        notifier.answeredElsewhere(PAGE)
        n = posted()
        assertEquals("Answered on another phone", n.title())
        assertEquals(PageNotifier.SHORT_LIVED_MS, n.timeoutAfter)
    }

    @Test
    fun missedLeavesAPersistentNotificationNamingTheCaller() {
        notifier.incoming(normal, alerting = true)
        notifier.missed(PAGE, "Mom")
        val n = posted()
        assertEquals("Missed page from Mom", n.title())
        assertEquals(0L, n.timeoutAfter)
        assertEquals(0, n.flags and Notification.FLAG_ONGOING_EVENT)
        notifier.missed(PAGE, null)
        assertEquals("Missed page", posted().title())
    }

    @Test
    fun theSenderSeesWhoAnsweredAndATapOpensTheTalkScreen() {
        notifier.senderAnswered(PAGE, "Dad")
        val n = posted()
        assertEquals("Dad answered", n.title())
        val tap = shadowOf(n.contentIntent).savedIntent
        assertEquals(TalkActivity::class.java.name, tap.component?.className)
        assertEquals(TalkIntents.MODE_OUTGOING, tap.getStringExtra(TalkIntents.EXTRA_MODE))
    }

    @Test
    fun aCallOrTextPageAnsweredSaysWhatHappensNext() {
        notifier.senderAnswered(PAGE, "Dad", PageKind.CALL)
        val call = posted()
        assertEquals("Dad is calling you", call.title())
        // The page is over: there is no screen to return to.
        assertNull(call.contentIntent)
        notifier.senderAnswered(PAGE, "Dad", PageKind.TEXT)
        assertEquals("Dad opened your text", posted().title())
        notifier.senderAnswered(PAGE, null, PageKind.CALL)
        assertEquals("Your call is being returned", posted().title())
    }

    @Test
    fun anAnsweredPageOfUnknownKindOpensNoScreen() {
        notifier.senderAnswered(PAGE, "Dad", kind = null)
        val n = posted()
        assertEquals("Dad answered", n.title())
        assertNull(n.contentIntent)
    }

    @Test
    fun failedAndMissedSenderStatesPostAShortNotification() {
        notifier.senderState(PAGE, "failed", "Dad")
        assertEquals("Page to Dad failed", posted().title())
        notifier.senderState(PAGE, "missed", "Dad")
        assertEquals("Dad did not answer your page", posted().title())
    }

    @Test
    fun answeredByThisDeviceShowsAnAnsweredNotificationThatOpensTheTalkScreen() {
        notifier.answered(normal)
        val n = posted()
        assertEquals("Answered", n.title())
        assertEquals(AlertChannels.STATUS, n.channelId)
        assertEquals(PAGE, shadowOf(n.contentIntent).savedIntent.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
    }

    @Test
    fun testPushAndClear() {
        notifier.test()
        assertEquals(
            "Test push",
            shadowOf(manager).getNotification(PageNotifier.TEST_TAG, PageNotifier.TEST_NOTIFICATION_ID).title()
        )
        notifier.incoming(normal, alerting = true)
        notifier.clear(PAGE)
        assertNull(shadowOf(manager).getNotification(PAGE, PageNotifier.PAGE_NOTIFICATION_ID))
    }

    @Test
    fun anUnknownPageAcknowledgedElsewhereStillGetsAVisibleNotification() {
        notifier.acknowledgedUnknown(PAGE)
        assertEquals("Page acknowledged on another phone", posted().title())
    }

    @Test
    fun aRingingNotificationIsOngoingAndComesBackIfSwipedAway() {
        notifier.incoming(urgent, alerting = true)
        val n = posted()
        assertTrue(n.flags and Notification.FLAG_ONGOING_EVENT != 0)
        val delete = shadowOf(n.deleteIntent)
        assertTrue(delete.isBroadcast)
        assertEquals(AlertActionReceiver.ACTION_REPOST, delete.savedIntent.action)
        assertEquals(PAGE, delete.savedIntent.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        // Acknowledged: no longer ongoing, nothing to put back.
        notifier.acknowledged(urgent)
        assertEquals(0, posted().flags and Notification.FLAG_ONGOING_EVENT)
        assertNull(posted().deleteIntent)
    }

    @Test
    fun anUpdateOfAVisibleNotificationMakesNoSoundOfItsOwn() {
        // Only an update of a notification that is still showing is silent; one the user swiped away and
        // that is posted anew alerts again, which is acceptable while the page rings.
        notifier.incoming(normal, alerting = true, renotify = false)
        assertTrue(posted().flags and Notification.FLAG_ONLY_ALERT_ONCE != 0)
        notifier.incoming(normal, alerting = true)
        assertEquals(0, posted().flags and Notification.FLAG_ONLY_ALERT_ONCE)
    }

    @Test
    fun intentsOfDifferentPagesAndModesAreToldApartByTheirData() {
        notifier.incoming(urgent, alerting = true)
        val n = posted()
        val tap = shadowOf(n.contentIntent).savedIntent
        val full = shadowOf(n.fullScreenIntent).savedIntent
        assertEquals(TalkIntents.identity(PAGE, "answer"), tap.data)
        assertEquals(TalkIntents.identity(PAGE, "incoming"), full.data)
        assertEquals(TalkIntents.identity("other", "answer"), TalkIntents.intent(app, "other", "answer", null).data)
        val ack = shadowOf(n.actions.single().actionIntent).savedIntent
        assertEquals(TalkIntents.identity(PAGE, "ACKNOWLEDGE"), ack.data)
    }

    @Test
    fun anUnknownPageNotificationIsInformationalOnly() {
        notifier.acknowledgedUnknown(PAGE)
        assertNull(posted().contentIntent)
    }

    @Test
    fun anUrgentPostRecreatesTheChannelSoBypassDndCanBeApplied() {
        manager.deleteNotificationChannel(AlertChannels.PAGE_URGENT)
        assertNull(manager.getNotificationChannel(AlertChannels.PAGE_URGENT))
        notifier.incoming(urgent, alerting = true)
        assertTrue(manager.getNotificationChannel(AlertChannels.PAGE_URGENT).canBypassDnd())
    }

    @Test
    fun theForegroundNoticeIsOnItsOwnChannelAndOpensTheHighestRingingPage() {
        val n = AlertService.notification(app, urgent)
        assertEquals(AlertChannels.SERVICE, n.channelId)
        val tap = shadowOf(n.contentIntent).savedIntent
        assertEquals(TalkIntents.MODE_INCOMING, tap.getStringExtra(TalkIntents.EXTRA_MODE))
        assertEquals(PAGE, tap.getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        val normalTap = shadowOf(AlertService.notification(app, normal).contentIntent).savedIntent
        assertEquals(TalkIntents.MODE_ANSWER, normalTap.getStringExtra(TalkIntents.EXTRA_MODE))
        assertNull(AlertService.notification(app, null).contentIntent)
    }

    // --- call and text pages (ADR 0022) ---

    private fun Intent.assertHandoff(mode: String, kind: PageKind) {
        assertEquals(HandoffActivity::class.java.name, component?.className)
        assertEquals(PAGE, getStringExtra(TalkIntents.EXTRA_PAGE_ID))
        assertEquals(mode, getStringExtra(HandoffIntents.EXTRA_MODE))
        assertEquals(kind.wire, getStringExtra(HandoffIntents.EXTRA_KIND))
        assertEquals("user", getStringExtra(HandoffIntents.EXTRA_FROM_USER))
        assertEquals("Mom", getStringExtra(TalkIntents.EXTRA_CALLER_NAME))
    }

    @Test
    fun aCallPageSaysWhatItWantsAndItsTapAndButtonHandOff() {
        notifier.incoming(normal.copy(kind = PageKind.CALL), alerting = true)
        val n = posted()
        assertEquals(AlertChannels.PAGE_NORMAL, n.channelId)
        assertEquals("Mom wants a call back", n.title())
        assertEquals("Tap to call back.", n.text())
        assertNull(n.fullScreenIntent)
        shadowOf(n.contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_ANSWER, PageKind.CALL)
        assertEquals(listOf("Acknowledged", "Call back"), n.actions.map { it.title.toString() })
        shadowOf(n.actions[1].actionIntent).savedIntent.assertHandoff(HandoffIntents.MODE_ANSWER, PageKind.CALL)
    }

    @Test
    fun anUrgentTextPageShowsTheHandoffScreenFullScreen() {
        notifier.incoming(urgent.copy(kind = PageKind.TEXT), alerting = true)
        val n = posted()
        assertEquals(AlertChannels.PAGE_URGENT, n.channelId)
        assertEquals("Mom sent you a text", n.title())
        assertEquals("Urgent. Tap to open the message.", n.text())
        shadowOf(n.fullScreenIntent).savedIntent.assertHandoff(HandoffIntents.MODE_INCOMING, PageKind.TEXT)
        shadowOf(n.contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_ANSWER, PageKind.TEXT)
        assertEquals("Open message", n.actions[1].title.toString())
    }

    @Test
    fun anAcknowledgedCallPageIsQuietStillHandsOffAndHasNoButtons() {
        val call = normal.copy(kind = PageKind.CALL)
        notifier.acknowledged(call)
        assertEquals("Acknowledged. Tap to call back.", posted().text())
        assertEquals(0, posted().actions?.size ?: 0)
        shadowOf(posted().contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_ANSWER, PageKind.CALL)
        notifier.incoming(call, alerting = false, acknowledgedElsewhere = true)
        assertEquals("Acknowledged on another phone. Tap to call back.", posted().text())
    }

    @Test
    fun eachKindHasItsOwnIncomingText() {
        val cases = mapOf(
            PageKind.TALK to listOf("Page. Tap to answer.", "Urgent page. Tap to answer."),
            PageKind.CALL to listOf("Tap to call back.", "Urgent. Tap to call back."),
            PageKind.TEXT to listOf("Tap to open the message.", "Urgent. Tap to open the message.")
        )
        fun text(kind: PageKind, alerting: Boolean, urgent: Boolean) =
            app.getString(PageNotifier.incomingText(kind, alerting, acknowledgedElsewhere = false, urgent = urgent))
        for ((kind, texts) in cases) {
            assertEquals(texts, listOf(text(kind, true, urgent = false), text(kind, true, urgent = true)))
            assertTrue(text(kind, alerting = false, urgent = true).startsWith("Acknowledged. "))
        }
    }

    @Test
    fun missedCallAndTextPagesSayWhatWasMissedAndTheirTapHandsOff() {
        notifier.missed(PAGE, "Mom", PageKind.CALL, "user")
        assertEquals("Missed call request from Mom", posted().title())
        shadowOf(posted().contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_MISSED, PageKind.CALL)
        notifier.missed(PAGE, "Mom", PageKind.TEXT, "user")
        assertEquals("Missed text from Mom", posted().title())
        shadowOf(posted().contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_MISSED, PageKind.TEXT)
        notifier.missed(PAGE, null, PageKind.CALL, "user")
        assertEquals("Missed call request", posted().title())
        notifier.missed(PAGE, null, PageKind.TEXT, null)
        assertEquals("Missed text", posted().title())
        // Without a sender there is no one to hand off to.
        assertNull(posted().contentIntent)
        // A missed talk page has no tap, as before.
        notifier.missed(PAGE, "Mom")
        assertNull(posted().contentIntent)
    }

    @Test
    fun anAnsweredCallPageNeverOpensTheTalkScreenAndOnlyHandsOffAgain() {
        notifier.answered(normal.copy(kind = PageKind.CALL))
        shadowOf(posted().contentIntent).savedIntent.assertHandoff(HandoffIntents.MODE_MISSED, PageKind.CALL)
    }

    @Test
    fun theForegroundNoticeOfACallPageOpensItsHandoff() {
        val tap = shadowOf(AlertService.notification(app, urgent.copy(kind = PageKind.CALL)).contentIntent).savedIntent
        tap.assertHandoff(HandoffIntents.MODE_INCOMING, PageKind.CALL)
    }

    @Test
    fun leftoverOngoingPageNotificationsAreDroppedAndOthersKept() {
        val other = IncomingPage("other-page", "normal", "user", "Dad")
        notifier.incoming(normal, alerting = true)
        notifier.incoming(other, alerting = true)
        notifier.acknowledged(other)
        notifier.test()
        notifier.dropLeftovers()
        assertNull(shadowOf(manager).getNotification(PAGE, PageNotifier.PAGE_NOTIFICATION_ID))
        assertNotNull(shadowOf(manager).getNotification("other-page", PageNotifier.PAGE_NOTIFICATION_ID))
        assertNotNull(shadowOf(manager).getNotification(PageNotifier.TEST_TAG, PageNotifier.TEST_NOTIFICATION_ID))
    }
}
