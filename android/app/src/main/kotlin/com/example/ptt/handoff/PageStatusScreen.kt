package com.example.ptt.handoff

import android.util.Log
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.example.ptt.R
import com.example.ptt.alert.AlertEngine
import com.example.ptt.alert.PageNotices
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.ActivePageEntity
import com.example.ptt.data.ActivePageRepository
import com.example.ptt.data.PageRole
import com.example.ptt.outbox.Outbox
import com.example.ptt.outbox.OutboxAction
import com.example.ptt.push.ActivePageRules
import com.example.ptt.push.PageEvent
import com.example.ptt.push.SessionKeys
import com.example.ptt.talk.SendProgress
import com.example.ptt.talk.label
import dagger.hilt.android.lifecycle.HiltViewModel
import java.time.Clock
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * The sender's status screen of a call or text page (ADR 0022). [name] is the last name known for the receiver;
 * [progress] is null until the page's row has been read. [answered] stays once seen, even after the row is gone
 * (the server ends a call or text page at its first answer). [done] closes the screen.
 */
data class PageStatusUi(
    val name: String? = null,
    val kind: PageKind = PageKind.CALL,
    val progress: SendProgress? = null,
    val answered: Boolean = false,
    val ending: Boolean = false,
    val done: Boolean = false
)

/**
 * Which page's status screen is in front, so the push dispatcher posts "<name> is calling you" only when that
 * screen is not there to say it. A leaf object, like [com.example.ptt.talk.TalkHosting].
 */
class PageStatusShowing {
    @Volatile
    private var shown: String? = null

    fun show(pageId: String?) {
        shown = pageId
    }

    /** Clears [pageId] if it is still the one shown (a newer screen may have taken over). */
    fun hide(pageId: String) {
        if (shown == pageId) shown = null
    }

    fun isShowing(pageId: String): Boolean = shown == pageId
}

/**
 * What the status screen shows, from the sender's active-page row of the page and the push dispatcher's events.
 * It never starts the talk service or a WebSocket: a call or text page's sender never joins (protocol section 6);
 * every state reaches it by FCM. The work that must not be lost when the screen closes (End) runs on the
 * application [scope].
 */
@Suppress("LongParameterList", "TooManyFunctions")
@HiltViewModel
class PageStatusViewModel @Inject constructor(
    private val activePage: ActivePageRepository,
    private val outbox: Outbox,
    private val engine: AlertEngine,
    private val notices: PageNotices,
    private val sessionKeys: SessionKeys,
    private val pageEvents: @JvmSuppressWildcards SharedFlow<PageEvent>,
    private val scope: CoroutineScope,
    private val clock: Clock
) : ViewModel() {
    private val _ui = MutableStateFlow(PageStatusUi())
    val ui: StateFlow<PageStatusUi> = _ui

    @Volatile
    private var pageId: String? = null

    /** Whether the shown page's row has been seen: before that, its absence means nothing. */
    @Volatile
    private var seenRow = false

    private var closing: Job? = null

    init {
        viewModelScope.launch(start = CoroutineStart.UNDISPATCHED) {
            launch(start = CoroutineStart.UNDISPATCHED) { activePage.active.collect(::rowChanged) }
            launch(start = CoroutineStart.UNDISPATCHED) {
                pageEvents.collect {
                    when (it) {
                        is PageEvent.Answered -> if (it.pageId == pageId) answered()
                        is PageEvent.State -> if (it.pageId == pageId) SendProgress.of(it.state)?.let(::progress)
                        is PageEvent.Ended -> Unit
                    }
                }
            }
        }
    }

    /** The screen was opened for [id]; the same page again changes nothing. */
    fun show(id: String, name: String?) {
        if (pageId == id) {
            if (name != null) _ui.update { it.copy(name = name) }
            return
        }
        pageId = id
        seenRow = false
        closing?.cancel()
        _ui.value = PageStatusUi(name = name)
        viewModelScope.launch {
            val row = readRow(id)
            if (pageId != id) return@launch
            if (row == null) {
                // Over already (or never ours), unless the answer was seen while the row was read.
                if (!_ui.value.answered) finish()
            } else {
                seenRow = true
                sender(row)
            }
        }
    }

    /**
     * End: the same as the talk screen's sender End without the live session: the cancel (unless the page is
     * already over), then forget the page and close.
     */
    fun end() {
        val id = pageId ?: return
        val current = _ui.value
        if (current.ending || current.done) return
        _ui.update { it.copy(ending = true) }
        scope.launch {
            val live = current.progress?.terminal != true && !current.answered
            if (live) guarded("end") { outbox.enqueue(OutboxAction.Cancel(id)) }
            engine.end(id)
            notices.clear(id)
            sessionKeys.clear(id)
            guarded("end active page") { activePage.end(id) }
            _ui.update { it.copy(done = true) }
        }
    }

    private fun rowChanged(row: ActivePageEntity?) {
        val id = pageId ?: return
        val mine = row?.takeIf { it.pageId == id && it.role == PageRole.SENDER }
        when {
            mine != null -> {
                seenRow = true
                sender(mine)
            }

            // The dispatcher deletes the row when the page is over; the event that says why may follow it.
            seenRow -> gone(id)
        }
    }

    private fun sender(row: ActivePageEntity) {
        _ui.update { it.copy(kind = row.kind) }
        // A page still `sending` past its send window will never ring (ADR 0007).
        val overdue = row.state == ActivePageRules.STATE_SENDING &&
            clock.millis() - row.createdAt > Outbox.PAGE_SEND_WINDOW_MS
        val progress = if (overdue) SendProgress.FAILED else SendProgress.of(row.state)
        when (progress) {
            null -> Unit
            SendProgress.ANSWERED -> answered()
            else -> progress(progress)
        }
    }

    /** The row went away. Unless an answer or a final state explains it shortly, the page is over: close. */
    private fun gone(id: String) {
        if (closing?.isActive == true) return
        closing = viewModelScope.launch {
            delay(GONE_GRACE_MS)
            val ui = _ui.value
            if (pageId == id && !ui.answered && ui.progress?.terminal != true) finish()
        }
    }

    /** Forward only, as on the talk screen; a final state always wins. */
    private fun progress(next: SendProgress) = _ui.update {
        val forward = it.progress?.allows(next) ?: true
        if (!it.settled && forward) it.copy(progress = next) else it
    }

    /** Latched: "<name> is calling you" (or "opened your text"), then the screen closes. */
    private fun answered() {
        val current = _ui.value
        if (current.settled || current.progress?.terminal == true) return
        _ui.update { it.copy(progress = SendProgress.ANSWERED, answered = true) }
        closing?.cancel()
        closing = viewModelScope.launch {
            delay(ANSWERED_CLOSE_MS)
            finish()
        }
    }

    private fun finish() = _ui.update { it.copy(done = true) }

    /** Nothing moves the screen any more: answered, being ended, or closed. */
    private val PageStatusUi.settled: Boolean get() = answered || ending || done

    private suspend fun readRow(id: String): ActivePageEntity? = try {
        activePage.current()?.takeIf { it.pageId == id && it.role == PageRole.SENDER }
    } catch (e: CancellationException) {
        throw e
    } catch (@Suppress("TooGenericExceptionCaught") e: Exception) {
        Log.w(TAG, "active page unreadable: ${e.javaClass.simpleName}")
        null
    }

    private suspend fun guarded(what: String, block: suspend () -> Unit) {
        try {
            block()
        } catch (e: CancellationException) {
            throw e
        } catch (@Suppress("TooGenericExceptionCaught") e: Exception) {
            Log.w(TAG, "$what failed: ${e.javaClass.simpleName}")
        }
    }

    companion object {
        private const val TAG = "PageStatus"

        /** How long the answer shows before the screen closes. */
        const val ANSWERED_CLOSE_MS = 2_000L

        /** How long a vanished row waits for the push that says why (it deletes the row before telling). */
        const val GONE_GRACE_MS = 1_500L
    }
}

/** The status screen: who and what, the progress (or the answer), and End. No hold-to-talk. */
@Composable
fun PageStatusScreen(ui: PageStatusUi, onEnd: () -> Unit) {
    Column(
        Modifier.fillMaxSize().safeDrawingPadding().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(24.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Text(title(ui), style = MaterialTheme.typography.headlineMedium)
        val line = when {
            ui.answered -> answeredLine(ui.kind, ui.name)
            ui.progress != null -> stringResource(ui.progress.label())
            else -> null
        }
        line?.let { Text(it, style = MaterialTheme.typography.titleLarge) }
        Button(
            onClick = onEnd,
            enabled = !ui.ending && !ui.done,
            modifier = Modifier.fillMaxWidth().heightIn(min = 72.dp)
        ) {
            Text(stringResource(ui.endLabel()), style = MaterialTheme.typography.titleLarge)
        }
    }
}

/**
 * The button's label. As on the talk screen, a page that is already over (lost, or answered: the server ends a
 * call or text page at its answer) has nothing to end, only a screen to close.
 */
@StringRes
internal fun PageStatusUi.endLabel(): Int =
    if (answered || progress?.terminal == true) R.string.talk_close else R.string.talk_end

@Composable
private fun title(ui: PageStatusUi): String = when {
    ui.kind == PageKind.TEXT && ui.name != null -> stringResource(R.string.status_text_to, ui.name)
    ui.kind == PageKind.TEXT -> stringResource(R.string.status_text_to_unknown)
    ui.name != null -> stringResource(R.string.status_call_to, ui.name)
    else -> stringResource(R.string.status_call_to_unknown)
}

/** "<name> is calling you" (call) or "<name> opened your text" (text); also the sender's notice. */
@Composable
private fun answeredLine(kind: PageKind, name: String?): String {
    val (named, nameless) = answeredText(kind)
    return if (name != null) stringResource(named, name) else stringResource(nameless)
}

/** The named and the nameless string of a call or text page's answer. */
fun answeredText(kind: PageKind): Pair<Int, Int> = when (kind) {
    PageKind.TEXT -> R.string.sender_opened_text to R.string.sender_opened_text_unknown
    else -> R.string.sender_calling_you to R.string.sender_calling_you_unknown
}
