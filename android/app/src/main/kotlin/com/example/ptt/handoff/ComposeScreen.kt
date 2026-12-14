package com.example.ptt.handoff

import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import com.example.ptt.MainActivity
import com.example.ptt.R
import com.example.ptt.crypto.EnvelopePayload
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.ActivePageRepository
import com.example.ptt.data.PageRole
import com.example.ptt.setup.RosterSync
import com.example.ptt.talk.PageSender
import com.example.ptt.talk.SendOutcome
import com.example.ptt.talk.SendRequest
import com.example.ptt.talk.attempt
import dagger.hilt.android.lifecycle.HiltViewModel
import dagger.hilt.android.qualifiers.ApplicationContext
import javax.inject.Inject
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * The compose screen of a [level] text page to [name] (null if unknown). [text] is the message being written;
 * [sent] is set once the SMS has gone, after which only the page is left to send. [error] says why the last
 * Send stopped. The text is redacted from [toString], so no log or crash report can carry it.
 */
data class ComposeUi(
    val name: String?,
    val level: String,
    val text: String = "",
    val sending: Boolean = false,
    val error: String? = null,
    val sent: Boolean = false
) {
    override fun toString(): String =
        "ComposeUi(name=$name, level=$level, text=<${text.length} chars>, sending=$sending, error=$error, sent=$sent)"
}

sealed interface ComposeEvent {
    /** The screen is done: the status screen (or the home screen) was started already, or there is nothing to do. */
    data object Close : ComposeEvent
}

/**
 * The text page's compose screen (spec "Call and text pages", ADR 0022). [send] sends the message as an SMS and,
 * only once every part is reported sent, the page; if the SMS fails nothing is paged and the text stays for
 * another try. The text lives only in this view model's memory: never in a saved-state bundle, the database,
 * the outbox, a request or a log. The work runs on the application scope, so leaving the screen mid-send still
 * finishes it (and opens the status screen from the application context).
 */
@Suppress("LongParameterList", "TooManyFunctions")
@HiltViewModel
class ComposeViewModel @Inject constructor(
    private val sms: SmsSender,
    private val sender: PageSender,
    private val rosterSync: RosterSync,
    private val activePage: ActivePageRepository,
    @ApplicationContext private val context: Context,
    private val scope: CoroutineScope
) : ViewModel() {
    private val _ui = MutableStateFlow(ComposeUi(null, EnvelopePayload.LEVEL_NORMAL))
    val ui: StateFlow<ComposeUi> = _ui

    private val _confirm = MutableStateFlow<EndQuestion?>(null)

    /** A live page holds the slot after the SMS was sent: ask before ending it ([confirmEnd] or [dismissConfirm]). */
    val confirm: StateFlow<EndQuestion?> = _confirm

    private val channel = Channel<ComposeEvent>(Channel.BUFFERED)
    val events: Flow<ComposeEvent> = channel.receiveAsFlow()

    private var request: SendRequest? = null
    private var finished = false

    /** "End the current page with [peerName]?" */
    data class EndQuestion(val peerName: String?)

    /**
     * Takes [new] as the text page to compose. A repeat is ignored, and so is another while a message is written,
     * being sent or sent: the screen never drops what the user typed or sent for a second intent.
     */
    @Synchronized
    fun open(new: SendRequest) {
        val ui = _ui.value
        val busy = ui.sending || ui.sent || (request != null && ui.text.isNotEmpty())
        if (new == request || finished || busy) return
        request = new
        _ui.value = ComposeUi(new.name, new.level)
    }

    @Synchronized
    fun edit(text: String) {
        val ui = _ui.value
        if (!ui.sending && !ui.sent && !finished) _ui.value = ui.copy(text = text, error = null)
    }

    /**
     * Sends the SMS and then the page; once the SMS has gone, only the page. Ignored while a send is under way,
     * while the End question is up, and for a blank message.
     */
    @Synchronized
    fun send() {
        val req = request
        val ui = _ui.value
        val idle = !finished && !ui.sending && _confirm.value == null
        val ready = ui.sent || ui.text.isNotBlank()
        if (req == null || !idle || !ready) return
        _ui.value = ui.copy(sending = true, error = null)
        scope.launch {
            val stop = if (ui.sent) null else sendSms(req, ui.text)
            if (stop != null) {
                _ui.update {
                    it.copy(sending = false, error = stop.error, text = if (stop.clearText) "" else it.text)
                }
            } else {
                // Sent: the text is not needed any more, and keeping it would only invite a second SMS.
                _ui.update { it.copy(text = "", sent = true) }
                page(req, endCurrent = false)
            }
        }
    }

    /** The user agreed to end the current page: send the text page now. The SMS is not sent again. */
    @Synchronized
    fun confirmEnd() {
        val req = request ?: return
        if (finished || _confirm.value == null || _ui.value.sending) return
        _confirm.value = null
        _ui.update { it.copy(sending = true) }
        scope.launch { page(req, endCurrent = true) }
    }

    /**
     * The question was dismissed: the current page stays. The screen stays too, with "Send the page" (the SMS has
     * gone already); leaving it takes the screen's own Cancel.
     */
    @Synchronized
    fun dismissConfirm() {
        _confirm.value = null
    }

    /**
     * Cancel or Back: nothing more is sent from here. Ignored while a send is under way, so its outcome (the
     * status screen, the End question or an error) is never lost behind a closed screen.
     */
    @Synchronized
    fun close() {
        if (!finished && !_ui.value.sending) finish()
    }

    /** Null if the SMS was sent, otherwise why not. */
    private suspend fun sendSms(req: SendRequest, text: String): Stop? {
        val number = numberOf(req.userId)
        val failure = number?.let { (sms.send(it, text) as? SmsResult.Failed)?.reason }
        // On a timeout the SMS may have gone without Android saying so: a plain Send again could text it twice, so
        // the message is cleared and has to be written (or pasted) again on purpose.
        return when {
            number == null -> Stop(context.getString(R.string.compose_no_number))
            failure == null -> null
            failure == SmsSender.NO_PERMISSION -> Stop(context.getString(R.string.compose_no_permission))
            failure == SmsSender.TIMEOUT -> Stop(context.getString(R.string.compose_sms_unconfirmed), clearText = true)
            else -> Stop(context.getString(R.string.compose_sms_failed, failure))
        }
    }

    /** Why a send stopped before the page: the [error] to show, and whether the message is dropped. */
    private data class Stop(val error: String, val clearText: Boolean = false)

    private suspend fun numberOf(userId: String): String? = try {
        rosterSync.heldRoster()?.phoneOf(userId)
    } catch (e: CancellationException) {
        throw e
    } catch (@Suppress("TooGenericExceptionCaught") e: Exception) {
        // Reads as "no number"; only the type is logged.
        Log.w(TAG, "roster unreadable: ${e.javaClass.simpleName}")
        null
    }

    private suspend fun page(req: SendRequest, endCurrent: Boolean) {
        val outcome = outcome(req, endCurrent)
        synchronized(this) {
            when (outcome) {
                is SendOutcome.Open -> {
                    openSentPage(context, outcome.pageId, PageKind.TEXT, req.name)
                    finish()
                }

                is SendOutcome.Ask -> {
                    _ui.update { it.copy(sending = false) }
                    _confirm.value = EndQuestion(outcome.peerName)
                }

                SendOutcome.UpdateRequired -> {
                    context.startActivity(
                        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                    finish()
                }

                is SendOutcome.Message -> {
                    val why = if (outcome.name != null) {
                        context.getString(outcome.res, outcome.name)
                    } else {
                        context.getString(outcome.res)
                    }
                    val error = context.getString(R.string.compose_page_failed, why)
                    _ui.update { it.copy(sending = false, error = error) }
                }
            }
        }
    }

    private suspend fun outcome(req: SendRequest, endCurrent: Boolean): SendOutcome {
        val result = sender.attempt(req.userId, req.name, req.level, endCurrent, PageKind.TEXT)
        if (result !is SendOutcome.Ask) return result
        // A text page to the same person at the same level, sent from this phone, is live: the new SMS is in the
        // same thread, so that page already asks them to open it.
        val row = activePage.current()
        val same = row != null && row.role == PageRole.SENDER && row.peerUserId == req.userId &&
            row.level == req.level && row.kind == PageKind.TEXT
        return if (same) SendOutcome.Open(row.pageId, PageKind.TEXT) else result
    }

    private fun finish() {
        finished = true
        channel.trySend(ComposeEvent.Close)
    }

    private companion object {
        const val TAG = "Compose"
    }
}

/**
 * The compose screen: who the text page is for, the message, and Send. While sending there is a spinner and no
 * Close; once the SMS has gone (and the page did not), Send sends only the page.
 */
@Composable
fun ComposeScreen(ui: ComposeUi, onEdit: (String) -> Unit, onSend: () -> Unit, onClose: () -> Unit) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)
    ) {
        Text(title(ui), style = MaterialTheme.typography.headlineSmall)
        if (ui.sent) {
            Text(stringResource(R.string.compose_sms_sent))
        } else {
            OutlinedTextField(
                value = ui.text,
                onValueChange = onEdit,
                enabled = !ui.sending,
                label = { Text(stringResource(R.string.compose_message)) },
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
                modifier = Modifier.fillMaxWidth().heightIn(min = 120.dp)
            )
            Text(stringResource(R.string.compose_explain), style = MaterialTheme.typography.bodyMedium)
        }
        ui.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        if (ui.sending) {
            CircularProgressIndicator()
        } else {
            Button(
                onClick = onSend,
                enabled = ui.sent || ui.text.isNotBlank(),
                modifier = Modifier.fillMaxWidth().heightIn(min = 56.dp)
            ) { Text(stringResource(if (ui.sent) R.string.compose_send_page else R.string.compose_send)) }
            TextButton(onClick = onClose) { Text(stringResource(R.string.devices_cancel)) }
        }
    }
}

@Composable
private fun title(ui: ComposeUi): String {
    val urgent = ui.level == EnvelopePayload.LEVEL_URGENT
    return when {
        ui.name == null && urgent -> stringResource(R.string.compose_title_urgent_unknown)
        ui.name == null -> stringResource(R.string.compose_title_unknown)
        urgent -> stringResource(R.string.compose_title_urgent, ui.name)
        else -> stringResource(R.string.compose_title, ui.name)
    }
}
