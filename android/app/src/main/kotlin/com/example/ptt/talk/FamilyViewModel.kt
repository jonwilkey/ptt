package com.example.ptt.talk

import androidx.annotation.StringRes
import androidx.lifecycle.ViewModel
import com.example.ptt.R
import com.example.ptt.crypto.PageKind
import com.example.ptt.data.RosterEntity
import com.example.ptt.data.RosterRepository
import com.example.ptt.handoff.ChooserOptions
import com.example.ptt.net.DeviceTokenStore
import com.example.ptt.setup.RosterView
import com.example.ptt.setup.toRoster
import dagger.hilt.android.lifecycle.HiltViewModel
import java.util.concurrent.atomic.AtomicBoolean
import javax.inject.Inject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch

/** One person of the family (not one phone) that can be paged. */
data class FamilyPerson(val userId: String, val name: String)

/**
 * Everyone in the verified roster except the user of the phone with [deviceId], one entry per person; null when
 * there is no readable roster. Shared by the Family screen and the home-screen widget.
 */
internal fun familyPeople(entity: RosterEntity?, deviceId: String?): List<FamilyPerson>? {
    val view = entity.toRoster()?.let { RosterView(it, deviceId) } ?: return null
    val self = view.roster.find(view.selfId.orEmpty())?.userId
    return view.people.filter { it.userId != self }.map { FamilyPerson(it.userId, it.displayName) }
}

/** The question asked before a live page is ended for a new one of [kind]. */
data class FamilyConfirm(
    val person: FamilyPerson,
    val level: String,
    val currentName: String?,
    val kind: PageKind = PageKind.TALK
)

/** The Talk / Call / Text chooser of a tap on Page or Urgent (ADR 0022). */
data class FamilyChooser(val person: FamilyPerson, val level: String, val options: ChooserOptions)

sealed interface FamilyEvent {
    /** The page was stored and queued: open the sender's screen for it (talk or status, by [kind]). */
    data class Open(val pageId: String, val name: String, val kind: PageKind = PageKind.TALK) : FamilyEvent

    /** Text was chosen: open the compose screen for a [level] text page to [person]. Nothing is sent yet. */
    data class Compose(val person: FamilyPerson, val level: String) : FamilyEvent

    /** Nothing was sent; [name] fills the message's `%1$s`, if it has one. */
    data class Message(@StringRes val res: Int, val name: String? = null) : FamilyEvent
}

/**
 * The Family screen: everyone in the verified roster except this phone's own user, each with Page and Urgent.
 * Sending runs on the application scope, so leaving the screen never abandons a page half-stored.
 */
@HiltViewModel
class FamilyViewModel @Inject constructor(
    rosters: RosterRepository,
    tokens: DeviceTokenStore,
    private val sender: PageSender,
    private val scope: CoroutineScope
) : ViewModel() {
    /** Null while there is no readable verified roster: that is not an empty family. */
    val people: Flow<List<FamilyPerson>?> = rosters.roster.map { familyPeople(it, tokens.deviceId()) }

    private val _confirm = MutableStateFlow<FamilyConfirm?>(null)
    val confirm: StateFlow<FamilyConfirm?> = _confirm

    private val eventChannel = Channel<FamilyEvent>(Channel.BUFFERED)
    val events: Flow<FamilyEvent> = eventChannel.receiveAsFlow()

    private val _chooser = MutableStateFlow<FamilyChooser?>(null)
    val chooser: StateFlow<FamilyChooser?> = _chooser

    private val sending = AtomicBoolean(false)

    /** Numbers the taps that open the chooser: only the latest one's options may show it. */
    private var chooserTap = 0

    /**
     * A tap on Page or Urgent: shows the chooser for [person] and [level], with what the roster allows. A newer
     * tap, a dismissal or a choice in the meantime drops this tap's late result.
     */
    fun choose(person: FamilyPerson, level: String) {
        val tap = synchronized(this) { ++chooserTap }
        scope.launch {
            val options = sender.options(person.userId)
            synchronized(this@FamilyViewModel) {
                if (tap == chooserTap) _chooser.value = FamilyChooser(person, level, options)
            }
        }
    }

    @Synchronized
    fun dismissChooser() {
        chooserTap++
        _chooser.value = null
    }

    /**
     * A choice in the chooser (or a direct send). With a live page in the slot this asks first; see [confirmEnd].
     * Text sends nothing here: its compose screen sends the SMS and then the page.
     */
    fun page(person: FamilyPerson, level: String, kind: PageKind = PageKind.TALK) {
        dismissChooser()
        if (kind == PageKind.TEXT) {
            eventChannel.trySend(FamilyEvent.Compose(person, level))
        } else {
            send(person, level, kind, endCurrent = false)
        }
    }

    /** The user agreed to end the current page for the one in [confirm]. */
    fun confirmEnd() {
        val pending = _confirm.value ?: return
        _confirm.value = null
        send(pending.person, pending.level, pending.kind, endCurrent = true)
    }

    fun dismissConfirm() {
        _confirm.value = null
    }

    private fun send(person: FamilyPerson, level: String, kind: PageKind, endCurrent: Boolean) {
        // A second tap while the first is being stored would find the first page and ask to end it.
        if (!sending.compareAndSet(false, true)) return
        scope.launch {
            try {
                when (val outcome = sender.attempt(person.userId, person.name, level, endCurrent, kind)) {
                    is SendOutcome.Open ->
                        eventChannel.send(FamilyEvent.Open(outcome.pageId, person.name, outcome.kind))

                    is SendOutcome.Ask -> _confirm.value = FamilyConfirm(person, level, outcome.peerName, kind)

                    SendOutcome.UpdateRequired ->
                        eventChannel.send(FamilyEvent.Message(R.string.send_update_required))

                    is SendOutcome.Message -> eventChannel.send(FamilyEvent.Message(outcome.res, outcome.name))
                }
            } finally {
                sending.set(false)
            }
        }
    }
}

/** The line for a result that sent nothing and is not a question; the callers handle `Sent`, `Busy` and `NoDevices`. */
@StringRes
internal fun SendResult.failureMessage(): Int = when (this) {
    SendResult.KeysUnavailable -> R.string.send_keys_unavailable
    SendResult.UpdateRequired -> R.string.send_update_required
    SendResult.Error -> R.string.send_error
    else -> R.string.send_not_ready
}
