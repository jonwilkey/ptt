package com.example.ptt.talk

import android.content.Context
import android.content.Intent
import androidx.annotation.StringRes
import androidx.lifecycle.ViewModel
import com.example.ptt.MainActivity
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.ActivePageEntity
import com.example.ptt.data.ActivePageRepository
import com.example.ptt.data.PageRole
import com.example.ptt.handoff.ChooserOptions
import com.example.ptt.handoff.ComposeIntents
import com.example.ptt.handoff.openSentPage
import dagger.hilt.android.lifecycle.HiltViewModel
import dagger.hilt.android.qualifiers.ApplicationContext
import javax.inject.Inject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch

/** A page to send: [name] is display only (the chooser, the question, the sender's screen), never an identity. */
data class SendRequest(val userId: String, val level: String, val name: String?)

sealed interface SendUi {
    /** Waiting for the unlock prompt's answer; Close gives up. */
    data object Unlocking : SendUi

    /** Working out the chooser or sending: nothing to ask, and no Close (the page may be being stored). */
    data object Working : SendUi

    /** Talk, Call or Text (ADR 0022); Close gives up. */
    data class Choose(val options: ChooserOptions) : SendUi

    /** A live page holds the slot; [peerName] is who it is with. */
    data class Confirm(val peerName: String?) : SendUi

    /** Nothing was sent; the screen says why and offers Close. */
    data class Failed(@StringRes val res: Int, val name: String?) : SendUi
}

sealed interface SendEvent {
    /** The sender's screen (talk or status, by [kind]) was started already; this screen is done. */
    data class Open(val pageId: String, val name: String?, val kind: PageKind = PageKind.TALK) : SendEvent

    /** Close the screen without opening anything. */
    data object Close : SendEvent
}

/**
 * The send entry point's logic (spec "Sending a page", "Lock screen"). One instance serves one [SendActivity]
 * across rotation; the send runs on the application scope like the Family screen's. After the unlock the
 * chooser shows ([run]); a page is sent only through [choose] (from the chooser) or [confirmEnd] (after the user
 * agreed), each guarded so a repeat intent, a second callback or a recreation can never send twice.
 */
@Suppress("TooManyFunctions")
@HiltViewModel
class SendViewModel @Inject constructor(
    private val sender: PageSender,
    private val activePage: ActivePageRepository,
    @ApplicationContext private val context: Context,
    private val scope: CoroutineScope
) : ViewModel() {
    private val _ui = MutableStateFlow<SendUi>(SendUi.Unlocking)
    val ui: StateFlow<SendUi> = _ui

    private val channel = Channel<SendEvent>(Channel.BUFFERED)
    val events: Flow<SendEvent> = channel.receiveAsFlow()

    private val _accepted = MutableStateFlow<SendRequest?>(null)

    /** The request being carried out (what the chooser is for): the last one [accept] took, never a rejected one. */
    val accepted: StateFlow<SendRequest?> = _accepted

    private var request: SendRequest?
        get() = _accepted.value
        set(value) {
            _accepted.value = value
        }
    private var kind = PageKind.TALK
    private var inFlight = false
    private var finished = false
    private var unlockToken = 0

    /** Whether any request was ever accepted; false on a fresh view model after process death. */
    @get:Synchronized
    val started: Boolean get() = request != null

    /**
     * Takes [new] as the request to carry out, returning whether the caller should now get the unlock and
     * call [run]. A repeat of the request being waited on, chosen or asked about, anything while a send is under
     * way, and anything after the screen has finished, are ignored.
     */
    @Synchronized
    fun accept(new: SendRequest): Boolean {
        val repeat = new == request && _ui.value !is SendUi.Failed
        val accepted = !finished && !inFlight && !repeat
        if (accepted) {
            request = new
            _ui.value = SendUi.Unlocking
        }
        return accepted
    }

    /**
     * Numbers an unlock prompt for the request just accepted. A newer request's prompt cancels the older one
     * in the system, and that cancel must not close the screen: only the latest prompt's answer counts.
     */
    @Synchronized
    fun newUnlock(): Int = ++unlockToken

    /** The answer of the unlock prompt numbered [token]: choose on success, close otherwise; stale ones are ignored. */
    fun unlocked(token: Int, success: Boolean) {
        synchronized(this) { if (token != unlockToken) return }
        if (success) run() else cancel()
    }

    /** The phone is unlocked: show the chooser for the accepted request. Nothing is sent yet. */
    @Synchronized
    fun run() {
        val req = request ?: return
        if (finished || inFlight || _ui.value !is SendUi.Unlocking) return
        inFlight = true
        _ui.value = SendUi.Working
        scope.launch {
            val options = sender.options(req.userId)
            synchronized(this@SendViewModel) {
                inFlight = false
                if (!finished && request == req) _ui.value = SendUi.Choose(options)
            }
        }
    }

    /**
     * The user chose [chosen] in the chooser: send it, asking first if a page of another person, level or kind
     * is live. Text sends nothing here: it opens the compose screen, which sends the SMS and then the page. Only
     * from the chooser, and only a choice it offers.
     */
    @Synchronized
    fun choose(chosen: PageKind) {
        val ui = _ui.value as? SendUi.Choose ?: return
        val offered = when (chosen) {
            PageKind.TALK -> ui.options.talk
            PageKind.CALL -> ui.options.call
            PageKind.TEXT -> ui.options.text
        }
        when {
            !offered -> Unit

            chosen == PageKind.TEXT -> compose()

            else -> {
                kind = chosen
                send(endCurrent = false)
            }
        }
    }

    /** The user agreed to end the current page for the request, of the kind already chosen. */
    @Synchronized
    fun confirmEnd() {
        if (_ui.value is SendUi.Confirm) send(endCurrent = true)
    }

    /** Cancel, or the unlock failed: nothing is sent and any current page is left alone. */
    @Synchronized
    fun cancel() {
        if (finished || inFlight) return
        finish(SendEvent.Close)
    }

    @Synchronized
    private fun send(endCurrent: Boolean) {
        val req = request ?: return
        if (finished || inFlight) return
        val chosen = kind
        inFlight = true
        _ui.value = SendUi.Working
        scope.launch {
            val next = outcome(req, chosen, endCurrent)
            synchronized(this@SendViewModel) {
                inFlight = false
                when (next) {
                    is SendOutcome.Open -> open(next.pageId, req.name, next.kind)
                    is SendOutcome.Ask -> _ui.value = SendUi.Confirm(next.peerName)
                    SendOutcome.UpdateRequired -> openUpdateRequired()
                    is SendOutcome.Message -> _ui.value = SendUi.Failed(next.res, next.name)
                }
            }
        }
    }

    private suspend fun outcome(req: SendRequest, chosen: PageKind, endCurrent: Boolean): SendOutcome {
        val result = sender.attempt(req.userId, req.name, req.level, endCurrent, chosen)
        if (result !is SendOutcome.Ask) return result
        // The same person at the same level and of the same kind, sent from this phone: that page is the one asked for.
        val row = activePage.current()
        return if (row != null && row.isSentTo(req, chosen)) {
            SendOutcome.Open(row.pageId, row.kind)
        } else {
            result
        }
    }

    /**
     * Opens the sender's screen from the application context, not through the activity: with Back pressed during
     * the send the activity may be gone, and the page would be sent with nobody shown it.
     */
    private fun open(pageId: String, name: String?, kind: PageKind) {
        openSentPage(context, pageId, kind, name)
        finish(SendEvent.Open(pageId, name, kind))
    }

    /** Opens the compose screen for the request (the unlock has passed already) and closes this one. */
    private fun compose() {
        val req = request ?: return
        context.startActivity(ComposeIntents.intent(context, req.userId, req.level, req.name))
        finish(SendEvent.Close)
    }

    /** The home screen is the "Update required" screen while the app is too old; show it instead of sending. */
    private fun openUpdateRequired() {
        context.startActivity(Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        finish(SendEvent.Close)
    }

    private fun ActivePageEntity.isSentTo(req: SendRequest, chosen: PageKind) =
        role == PageRole.SENDER && peerUserId == req.userId && level == req.level && kind == chosen

    private fun finish(event: SendEvent) {
        finished = true
        channel.trySend(event)
    }
}
