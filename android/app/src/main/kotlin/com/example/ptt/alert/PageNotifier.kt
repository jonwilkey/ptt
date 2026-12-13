package com.example.ptt.alert

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.annotation.StringRes
import androidx.core.app.NotificationCompat
import com.example.ptt.R
import com.example.ptt.crypto.PageKind
import com.example.ptt.handoff.HandoffActivity
import com.example.ptt.handoff.HandoffIntents
import com.example.ptt.handoff.HandoffPage
import com.example.ptt.handoff.answeredText
import com.example.ptt.handoff.handoffButton
import com.example.ptt.handoff.handoffLine
import com.example.ptt.handoff.handoffPage
import com.example.ptt.talk.TalkIntents

/**
 * Posts every page notification. All notifications of one page share the tag (the page id) and id
 * [PAGE_NOTIFICATION_ID], so each state replaces the previous one: the incoming-page notification becomes
 * the quiet "acknowledged" one, then "Page cancelled" or "Missed page from ...".
 */
class PageNotifier(private val context: Context) : PageNotices {
    private val manager: NotificationManager? get() = context.getSystemService(NotificationManager::class.java)

    override fun incoming(page: IncomingPage, alerting: Boolean, acknowledgedElsewhere: Boolean, renotify: Boolean) {
        // Bypass-DND only sticks if the channel is (re)created while the app holds Do Not Disturb access.
        if (alerting && page.urgent) AlertChannels.create(context)
        val channel = when {
            !alerting -> AlertChannels.QUIET
            page.urgent -> AlertChannels.PAGE_URGENT
            else -> AlertChannels.PAGE_NORMAL
        }
        val builder = base(channel)
            .setContentTitle(incomingTitle(page))
            .setContentText(context.getString(incomingText(page.kind, alerting, acknowledgedElsewhere, page.urgent)))
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setAutoCancel(false)
            .setOnlyAlertOnce(!renotify)
            .setContentIntent(open(page, TalkIntents.MODE_ANSWER))
        if (alerting) {
            // A ringing page must not be swipeable into a tone that nothing on screen can stop: it is ongoing,
            // and if the user removes it anyway (Android 14 allows that) it is posted again while still
            // ringing. That is a new post, so it alerts again; only an update of a visible one is silent.
            builder.setOngoing(true)
                .setDeleteIntent(action(page.pageId, AlertActionReceiver.ACTION_REPOST))
                .setPriority(NotificationCompat.PRIORITY_MAX)
                .addAction(
                    0,
                    context.getString(R.string.action_acknowledged),
                    action(page.pageId, AlertActionReceiver.ACTION_ACKNOWLEDGE)
                )
            // A call or text page's own button (Call back / Open message) does what its tap does.
            if (page.kind.handsOff) {
                builder.addAction(0, context.getString(handoffButton(page.kind)), open(page, TalkIntents.MODE_ANSWER))
            }
            if (page.urgent) builder.setFullScreenIntent(open(page, TalkIntents.MODE_INCOMING), true)
        }
        notify(page.pageId, builder.build())
    }

    override fun acknowledged(page: IncomingPage) = incoming(page, alerting = false)

    private fun incomingTitle(page: IncomingPage): String {
        val name = page.fromName ?: context.getString(R.string.unknown_caller)
        val title = when {
            page.kind.handsOff -> handoffLine(page.kind)
            page.urgent -> R.string.notif_urgent_title
            else -> R.string.notif_normal_title
        }
        return context.getString(title, name)
    }

    /**
     * A talk page opens the talk screen; a call or text page opens [HandoffActivity], which unlocks, answers and
     * hands off ([HandoffIntents.MODE_ANSWER]) or, for the urgent full-screen intent, shows its button first.
     * [mode] is the [TalkIntents] mode; [HandoffIntents] uses the same two words.
     */
    private fun open(page: IncomingPage, mode: String): PendingIntent = if (page.kind.handsOff) {
        HandoffIntents.pendingIntent(context, page.handoffPage(), mode)
    } else {
        talk(page.pageId, mode, page.fromName)
    }

    override fun answered(page: IncomingPage) {
        val name = page.fromName ?: context.getString(R.string.unknown_caller)
        // An answered call or text page has ended: its tap only hands off again (no second answer), never the
        // talk screen.
        val mode = if (page.kind.handsOff) HandoffIntents.MODE_MISSED else TalkIntents.MODE_ANSWER
        val notification = base(AlertChannels.STATUS)
            .setContentTitle(context.getString(R.string.notif_answered_title))
            .setContentText(context.getString(R.string.notif_answered_text, name))
            .setContentIntent(open(page, mode))
            .build()
        notify(page.pageId, notification)
    }

    override fun cancelled(pageId: String) = shortLived(pageId, R.string.notif_cancelled)

    override fun answeredElsewhere(pageId: String) = shortLived(pageId, R.string.notif_answered_elsewhere)

    /** A missed call or text page still hands off from its tap, with the number from this phone's roster. */
    override fun missed(pageId: String, name: String?, kind: PageKind, fromUser: String?) {
        val (from, nameless) = when (kind) {
            PageKind.TALK -> R.string.notif_missed_from to R.string.notif_missed
            PageKind.CALL -> R.string.notif_missed_call_from to R.string.notif_missed_call
            PageKind.TEXT -> R.string.notif_missed_text_from to R.string.notif_missed_text
        }
        val title = if (name != null) context.getString(from, name) else context.getString(nameless)
        val builder = base(AlertChannels.STATUS).setContentTitle(title).setAutoCancel(true)
        if (kind.handsOff && fromUser != null) {
            val page = HandoffPage(pageId, kind, fromUser, name)
            builder.setContentIntent(HandoffIntents.pendingIntent(context, page, HandoffIntents.MODE_MISSED))
        }
        notify(pageId, builder.build())
    }

    override fun acknowledgedUnknown(pageId: String) {
        val notification = base(AlertChannels.QUIET)
            .setContentTitle(context.getString(R.string.notif_acknowledged_elsewhere_title))
            .setAutoCancel(true)
            .build()
        notify(pageId, notification)
    }

    override fun senderAnswered(pageId: String, name: String?, kind: PageKind?) {
        val (named, nameless) = if (kind == null || kind == PageKind.TALK) {
            R.string.notif_sender_answered to R.string.notif_sender_answered_unknown
        } else {
            answeredText(kind)
        }
        val title = if (name != null) context.getString(named, name) else context.getString(nameless)
        val builder = base(AlertChannels.STATUS).setContentTitle(title).setAutoCancel(true)
        // A call or text page is over once answered: there is no screen of it to return to. Neither is there for
        // a page of unknown kind: the talk screen could be the wrong one.
        if (kind == PageKind.TALK) builder.setContentIntent(talk(pageId, TalkIntents.MODE_OUTGOING, name))
        notify(pageId, builder.build())
    }

    override fun senderState(pageId: String, state: String, name: String?) {
        val who = name ?: context.getString(R.string.unknown_caller)
        val title = when (state) {
            "failed" -> context.getString(R.string.notif_page_failed, who)
            else -> context.getString(R.string.notif_page_no_answer, who)
        }
        notify(pageId, base(AlertChannels.STATUS).setContentTitle(title).setAutoCancel(true).build())
    }

    override fun test() {
        val notification = base(AlertChannels.STATUS)
            .setContentTitle(context.getString(R.string.notif_test))
            .setAutoCancel(true)
            .build()
        manager?.notify(TEST_TAG, TEST_NOTIFICATION_ID, notification)
    }

    override fun clear(pageId: String) {
        manager?.cancel(pageId, PAGE_NOTIFICATION_ID)
    }

    override fun dropLeftovers() {
        val manager = manager ?: return
        manager.activeNotifications
            .filter { it.id == PAGE_NOTIFICATION_ID && it.tag != null }
            .filter { it.notification.flags and Notification.FLAG_ONGOING_EVENT != 0 }
            .forEach { manager.cancel(it.tag, it.id) }
    }

    private fun shortLived(pageId: String, title: Int) {
        val notification = base(AlertChannels.STATUS)
            .setContentTitle(context.getString(title))
            .setAutoCancel(true)
            .setTimeoutAfter(SHORT_LIVED_MS)
            .build()
        notify(pageId, notification)
    }

    private fun base(channel: String) = NotificationCompat.Builder(context, channel)
        .setSmallIcon(R.drawable.ic_launcher)
        .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        .setWhen(System.currentTimeMillis())

    private fun notify(pageId: String, notification: Notification) {
        manager?.notify(pageId, PAGE_NOTIFICATION_ID, notification)
    }

    private fun talk(pageId: String, mode: String, name: String?): PendingIntent =
        TalkIntents.pendingIntent(context, pageId, mode, name)

    /** A broadcast to [AlertActionReceiver]; the page id in the intent data keeps each page's intent distinct. */
    private fun action(pageId: String, action: String): PendingIntent = PendingIntent.getBroadcast(
        context,
        0,
        Intent(context, AlertActionReceiver::class.java)
            .setAction(action)
            .setData(TalkIntents.identity(pageId, action.substringAfterLast('.')))
            .putExtra(TalkIntents.EXTRA_PAGE_ID, pageId),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
    )

    companion object {
        /** The incoming notification's text: a call or text page says what its tap does. */
        @StringRes
        fun incomingText(kind: PageKind, alerting: Boolean, acknowledgedElsewhere: Boolean, urgent: Boolean): Int {
            val texts = INCOMING_TEXTS.getValue(kind)
            return when {
                acknowledgedElsewhere -> texts.acknowledgedElsewhere
                !alerting -> texts.acknowledgedHere
                urgent -> texts.urgent
                else -> texts.normal
            }
        }

        private class IncomingTexts(
            @StringRes val normal: Int,
            @StringRes val urgent: Int,
            @StringRes val acknowledgedHere: Int,
            @StringRes val acknowledgedElsewhere: Int
        )

        private val INCOMING_TEXTS = mapOf(
            PageKind.TALK to IncomingTexts(
                R.string.notif_normal_text,
                R.string.notif_urgent_text,
                R.string.notif_acknowledged_here,
                R.string.notif_acknowledged_elsewhere
            ),
            PageKind.CALL to IncomingTexts(
                R.string.notif_call_normal_text,
                R.string.notif_call_urgent_text,
                R.string.notif_call_acknowledged_here,
                R.string.notif_call_acknowledged_elsewhere
            ),
            PageKind.TEXT to IncomingTexts(
                R.string.notif_text_normal_text,
                R.string.notif_text_urgent_text,
                R.string.notif_text_acknowledged_here,
                R.string.notif_text_acknowledged_elsewhere
            )
        )

        const val PAGE_NOTIFICATION_ID = 1
        const val TEST_NOTIFICATION_ID = 2
        const val TEST_TAG = "test"

        /** "Page cancelled" and "Answered on another phone" remove themselves after this long. */
        const val SHORT_LIVED_MS = 10_000L
    }
}
