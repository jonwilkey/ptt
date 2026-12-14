package com.example.ptt.handoff

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.material3.Surface
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.example.ptt.crypto.PageKind
import com.example.ptt.talk.TalkIntents
import com.example.ptt.ui.theme.PttTheme
import dagger.hilt.android.AndroidEntryPoint
import javax.inject.Inject

/** The intent contract of [PageStatusActivity]: the sender's status screen of one call or text page. */
object PageStatusIntents {
    const val EXTRA_PAGE_ID = "com.example.ptt.extra.STATUS_PAGE_ID"

    /** Display only; absent if the opener could not name the receiver. */
    const val EXTRA_NAME = "com.example.ptt.extra.STATUS_NAME"

    fun intent(context: Context, pageId: String, name: String?): Intent =
        Intent(context, PageStatusActivity::class.java)
            .setData(TalkIntents.identity(pageId, "status"))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .putExtra(EXTRA_PAGE_ID, pageId)
            .apply { if (name != null) putExtra(EXTRA_NAME, name) }

    fun pendingIntent(context: Context, pageId: String, name: String?): PendingIntent = PendingIntent.getActivity(
        context,
        0,
        intent(context, pageId, name),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
    )
}

/**
 * The one way to open the sender's screen of a page this phone sent: the talk screen for a talk page, the status
 * screen for a call or text page (whose sender never joins a live session).
 */
fun sentPageIntent(context: Context, pageId: String, kind: PageKind, name: String?): Intent = when (kind) {
    PageKind.TALK -> TalkIntents.intent(context, pageId, TalkIntents.MODE_OUTGOING, name)
    PageKind.CALL, PageKind.TEXT -> PageStatusIntents.intent(context, pageId, name)
}

/** [sentPageIntent] as a notification's content intent. */
fun sentPagePendingIntent(context: Context, pageId: String, kind: PageKind, name: String?): PendingIntent =
    when (kind) {
        PageKind.TALK -> TalkIntents.pendingIntent(context, pageId, TalkIntents.MODE_OUTGOING, name)
        PageKind.CALL, PageKind.TEXT -> PageStatusIntents.pendingIntent(context, pageId, name)
    }

/** Starts the sender's screen of [pageId] (see [sentPageIntent]); [context] may be the application's. */
fun openSentPage(context: Context, pageId: String, kind: PageKind, name: String?) {
    context.startActivity(sentPageIntent(context, pageId, kind, name))
}

/**
 * Hosts [PageStatusScreen]. Not exported and not shown over the lock screen: it is the sender's, opened from the
 * chooser or the "Waiting for ..." notification. It finishes once the page is answered, over, or ended.
 */
@AndroidEntryPoint
class PageStatusActivity : ComponentActivity() {
    @Inject
    lateinit var showing: PageStatusShowing

    private val viewModel: PageStatusViewModel by viewModels()

    private var pageId: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (!handle(intent)) return
        setContent {
            PttTheme {
                val ui by viewModel.ui.collectAsState()
                LaunchedEffect(ui.done) { if (ui.done) finishAndRemoveTask() }
                Surface { PageStatusScreen(ui, viewModel::end) }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handle(intent)
    }

    override fun onStart() {
        super.onStart()
        pageId?.let(showing::show)
    }

    override fun onStop() {
        pageId?.let(showing::hide)
        super.onStop()
    }

    private fun handle(intent: Intent): Boolean {
        val id = intent.getStringExtra(PageStatusIntents.EXTRA_PAGE_ID)
        if (id == null) {
            finishAndRemoveTask()
            return false
        }
        pageId?.takeIf { it != id }?.let(showing::hide)
        pageId = id
        showing.show(id)
        viewModel.show(id, intent.getStringExtra(PageStatusIntents.EXTRA_NAME))
        return true
    }
}
