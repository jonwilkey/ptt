package com.example.ptt.handoff

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.withResumed
import com.example.ptt.R
import com.example.ptt.alert.IncomingPage
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.Roster
import com.example.ptt.push.PageEvent
import com.example.ptt.setup.RosterSync
import com.example.ptt.talk.BigButton
import com.example.ptt.talk.TalkIntents
import com.example.ptt.ui.theme.PttTheme
import dagger.hilt.android.AndroidEntryPoint
import javax.inject.Inject
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine

/**
 * The intent contract of [HandoffActivity], for a call or text page (ADR 0022). Every notification and
 * full-screen intent that opens it is built with [intent].
 *
 * - [TalkIntents.EXTRA_PAGE_ID]: the page.
 * - [EXTRA_MODE]: [MODE_ANSWER] (the notification's tap or its button: unlock, answer and hand off at once),
 *   [MODE_INCOMING] (the urgent full-screen intent: show the page with its button, which does that) or
 *   [MODE_MISSED] (a Missed or Answered notification's tap: the page has ended, so unlock and hand off only).
 * - [EXTRA_KIND]: the page's kind, `call` or `text`.
 * - [EXTRA_FROM_USER]: the sender's user id; the number is looked up in this phone's verified roster at the tap.
 * - [TalkIntents.EXTRA_CALLER_NAME]: the sender's name from the verified roster, display only.
 */
object HandoffIntents {
    const val EXTRA_MODE = "com.example.ptt.extra.HANDOFF_MODE"
    const val EXTRA_KIND = "com.example.ptt.extra.KIND"
    const val EXTRA_FROM_USER = "com.example.ptt.extra.FROM_USER"
    const val MODE_ANSWER = "answer"
    const val MODE_INCOMING = "incoming"
    const val MODE_MISSED = "missed"

    fun pendingIntent(context: Context, page: HandoffPage, mode: String): PendingIntent = PendingIntent.getActivity(
        context,
        0,
        intent(context, page, mode),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
    )

    fun intent(context: Context, page: HandoffPage, mode: String): Intent = Intent(context, HandoffActivity::class.java)
        .setData(TalkIntents.identity(page.pageId, "handoff-$mode"))
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        .putExtra(TalkIntents.EXTRA_PAGE_ID, page.pageId)
        .putExtra(EXTRA_MODE, mode)
        .putExtra(EXTRA_KIND, page.kind.wire)
        .putExtra(EXTRA_FROM_USER, page.fromUser)
        .apply { if (page.callerName != null) putExtra(TalkIntents.EXTRA_CALLER_NAME, page.callerName) }

    /** The page an intent built by [intent] is about, or null if it is not a whole call or text page intent. */
    fun page(intent: Intent): HandoffPage? {
        val pageId = intent.getStringExtra(TalkIntents.EXTRA_PAGE_ID)
        val kind = intent.getStringExtra(EXTRA_KIND)?.let(PageKind::fromWire)?.takeIf { it.handsOff }
        val fromUser = intent.getStringExtra(EXTRA_FROM_USER)
        if (pageId == null || kind == null || fromUser == null) return null
        return HandoffPage(pageId, kind, fromUser, intent.getStringExtra(TalkIntents.EXTRA_CALLER_NAME))
    }
}

/** What [HandoffActivity] needs of a call or text page: the number is looked up from [fromUser] at the tap. */
data class HandoffPage(val pageId: String, val kind: PageKind, val fromUser: String, val callerName: String?)

fun IncomingPage.handoffPage(): HandoffPage = HandoffPage(pageId, kind, fromUserId, fromName)

/** The headline of a call or text page, on the urgent screen and in its notification. */
@StringRes
fun handoffLine(kind: PageKind): Int =
    if (kind == PageKind.TEXT) R.string.handoff_text_line else R.string.handoff_call_line

/** The button of a call or text page, on the urgent screen and in its notification. */
@StringRes
fun handoffButton(kind: PageKind): Int =
    if (kind == PageKind.TEXT) R.string.handoff_open_message else R.string.handoff_call_back

/** [KeyguardGate] over [KeyguardManager.requestDismissKeyguard] for [activity], which must be showing. */
class ActivityKeyguard(private val activity: Activity) : KeyguardGate {
    private val manager: KeyguardManager? get() = activity.getSystemService(KeyguardManager::class.java)

    override val isLocked: Boolean get() = manager?.isKeyguardLocked == true

    override suspend fun dismiss(): Boolean {
        val manager = manager ?: return false
        return suspendCancellableCoroutine { cont ->
            manager.requestDismissKeyguard(
                activity,
                object : KeyguardManager.KeyguardDismissCallback() {
                    override fun onDismissSucceeded() = finish("succeeded", true)

                    override fun onDismissCancelled() = finish("cancelled", false)

                    override fun onDismissError() = finish("error", false)

                    private fun finish(how: String, unlocked: Boolean) {
                        Log.i("Handoff", "unlock $how")
                        if (cont.isActive) cont.resume(unlocked)
                    }
                }
            )
        }
    }
}

/**
 * Answers a call or text page and hands off to the dialer or SMS app (spec, "Call and text pages"). It shows over
 * the lock screen (the manifest and the calls below both ask for it) and owns the unlock, answer, handoff path
 * ([answerAndHandOff]): a cancelled unlock sends nothing and leaves the page alerting. For [HandoffIntents.MODE_INCOMING]
 * it is also the urgent full-screen screen of a call or text page, with its **Call back** / **Open message**
 * button; it closes when that page ends elsewhere.
 */
@AndroidEntryPoint
class HandoffActivity : ComponentActivity() {
    @Inject
    lateinit var answerer: HandoffAnswerer

    @Inject
    lateinit var rosterSync: RosterSync

    @Inject
    lateinit var pageEvents: SharedFlow<@JvmSuppressWildcards PageEvent>

    private var busy by mutableStateOf(false)

    private val focused = MutableStateFlow(false)

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        focused.value = hasFocus
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        val page = HandoffIntents.page(intent)
        val mode = intent.getStringExtra(HandoffIntents.EXTRA_MODE)
        if (page == null || mode == null) {
            finish()
            return
        }
        val name = page.callerName ?: getString(R.string.unknown_caller)
        val incoming = mode == HandoffIntents.MODE_INCOMING
        // A missed page has ended: nothing to answer, only the handoff.
        val answering = mode != HandoffIntents.MODE_MISSED
        setContent {
            PttTheme {
                HandoffScreen(page.kind, name, urgent = incoming, enabled = !busy) {
                    go(page, answering, finishOnCancel = false)
                }
            }
        }
        if (!incoming) {
            // A tap goes straight to the unlock. requestDismissKeyguard needs the activity showing and focused:
            // asked any earlier, while the lock screen is still closing its shade, Android cancels it at once.
            // Only once, and not if the button was already pressed (no second prompt after a cancel).
            lifecycleScope.launch {
                lifecycle.withResumed {}
                focused.first { it }
                if (!tried) go(page, answering, finishOnCancel = true)
            }
        }
        if (answering) {
            // The page ended (missed, cancelled, answered elsewhere): close, now or when the unlock in progress
            // returns. go() then answers and hands off nothing; the Missed notice, if any, still hands off.
            lifecycleScope.launch {
                pageEvents.filter { it is PageEvent.Ended && it.pageId == page.pageId }.first()
                ended = true
                if (!busy) finish()
            }
        }
    }

    /** The page ended while this screen was up ([PageEvent.Ended]). */
    private var ended = false

    /** Set by the first [go], so the automatic unlock never follows a manual one. */
    private var tried = false

    private fun go(page: HandoffPage, answering: Boolean, finishOnCancel: Boolean) {
        if (busy) return
        busy = true
        tried = true
        lifecycleScope.launch {
            val handoff = requireNotNull(handoffFor(page.kind, page.fromUser, heldRoster()))
            val canCall = checkSelfPermission(Manifest.permission.CALL_PHONE) == PackageManager.PERMISSION_GRANTED
            val keyguard = ActivityKeyguard(this@HandoffActivity)
            val pageId = page.pageId.takeIf { answering }
            // If the process dies between the enqueue and the start, the answer still goes out (the outbox is
            // durable) but no dialer or SMS app opens; the alert has stopped and nothing re-offers the handoff.
            // A narrow window (milliseconds), accepted: the sender sees the answer and can call again.
            // Set when the unlock succeeded but the page had ended meanwhile (ended can come from the local
            // 15-minute timer, which sends no PageEvent).
            var over = false
            val answer: suspend (String) -> Boolean = { id ->
                (!ended && answerer.answerIfLive(id)).also { over = !it }
            }
            val started = answerAndHandOff(pageId, handoff.intent(canCall), keyguard, answer) { start(handoff, it) }
            busy = false
            val done = started || over || ended
            if (done || finishOnCancel) finish()
        }
    }

    /** No roster (or an unreadable one) still hands off, with no number (protocol section 7). */
    private suspend fun heldRoster(): Roster = try {
        rosterSync.heldRoster()
    } catch (e: CancellationException) {
        throw e
    } catch (@Suppress("TooGenericExceptionCaught") e: Exception) {
        Log.w(TAG, "roster read failed: ${e.javaClass.simpleName}")
        null
    } ?: Roster(0, 0, emptyList())

    /** Starts [intent]; a call the system refuses (the permission just went) falls back to the prefilled dialer. */
    private fun start(handoff: Handoff, intent: Intent) {
        try {
            startActivity(intent)
        } catch (_: SecurityException) {
            tryStart(handoff.intent(canCall = false))
        } catch (_: ActivityNotFoundException) {
            Log.w(TAG, "no app for the handoff")
        }
    }

    private fun tryStart(intent: Intent) {
        try {
            startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            Log.w(TAG, "no app for the handoff")
        }
    }

    private companion object {
        const val TAG = "Handoff"
    }
}

@Composable
private fun HandoffScreen(kind: PageKind, name: String, urgent: Boolean, enabled: Boolean, onGo: () -> Unit) {
    Column(
        Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        if (urgent) Text(stringResource(R.string.talk_urgent_page), style = MaterialTheme.typography.titleLarge)
        Text(stringResource(handoffLine(kind), name), style = MaterialTheme.typography.headlineLarge)
        BigButton(handoffButton(kind), onGo, enabled = enabled)
    }
}
