package com.example.ptt.handoff

import android.content.Intent
import android.net.Uri
import androidx.core.net.toUri
import com.example.ptt.alert.AlertEngine
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.Roster
import javax.inject.Inject

/**
 * Where answering a call or text page takes the receiver (ADR 0022): the phone's own dialer or SMS app, on the
 * sender's number. [Call.number] and [Text.number] come from the receiver's own verified roster (protocol
 * section 7) and are null when it lists none: the handoff then opens the dialer or SMS app with no number.
 */
sealed interface Handoff {
    data class Call(val number: String?) : Handoff

    data class Text(val number: String?) : Handoff
}

/** The handoff of a page of [kind] from [fromUser], or null for a talk page, which opens the talk screen instead. */
fun handoffFor(kind: PageKind, fromUser: String, roster: Roster): Handoff? = when (kind) {
    PageKind.TALK -> null
    PageKind.CALL -> Handoff.Call(roster.phoneOf(fromUser))
    PageKind.TEXT -> Handoff.Text(roster.phoneOf(fromUser))
}

/**
 * The intent that starts the handoff. A call places itself (`ACTION_CALL`) only with a number and [canCall]
 * (`CALL_PHONE` granted); otherwise the dialer opens, with the number filled in if there is one. A text opens
 * the conversation with the number in the default SMS app (`smsto:`).
 */
fun Handoff.intent(canCall: Boolean): Intent = when (this) {
    is Handoff.Call -> when {
        number != null && canCall -> Intent(Intent.ACTION_CALL, Uri.fromParts(SCHEME_TEL, number, null))
        number != null -> Intent(Intent.ACTION_DIAL, Uri.fromParts(SCHEME_TEL, number, null))
        else -> Intent(Intent.ACTION_DIAL)
    }

    is Handoff.Text -> Intent(
        Intent.ACTION_SENDTO,
        if (number != null) Uri.fromParts(SCHEME_SMSTO, number, null) else "$SCHEME_SMSTO:".toUri()
    )
}

/**
 * The `answer` step of [answerAndHandOff]: the same answer as a talk page's ([AlertEngine.answer]: stop the
 * alert, clear the notification, enqueue `answer`, row `answered`, which also keeps a second tap from sending it
 * again), but only for a page this phone still rings or holds acknowledged. A page that ended while the unlock
 * was up (missed, cancelled, answered elsewhere) is not answered, and its "Missed ..." or "Answered on another
 * phone" notice is left alone. Once the server takes the answer, [AlertEngine] drops the row and session key.
 */
class HandoffAnswerer @Inject constructor(private val engine: AlertEngine) {
    /** Answers [pageId] and returns true, or returns false (doing nothing) if the page has ended. */
    suspend fun answerIfLive(pageId: String): Boolean {
        if (!engine.knows(pageId)) return false
        engine.answer(pageId)
        return true
    }
}

private const val SCHEME_TEL = "tel"
private const val SCHEME_SMSTO = "smsto"

/** The lock screen, as the answer path sees it. [ActivityKeyguard] is the real one. */
interface KeyguardGate {
    /** True while the lock screen is showing (secure or not). */
    val isLocked: Boolean

    /** Asks Android to dismiss the lock screen (the user unlocks). True once gone; false if cancelled or failed. */
    suspend fun dismiss(): Boolean
}

/**
 * The receiver's answer path for a call or text page: unlock, then answer, then hand off, in that order. On a
 * locked phone it first asks to unlock; if the unlock is cancelled or fails, nothing is answered and nothing
 * starts, so the page keeps alerting. On success, [answer] enqueues the page's `answer` (and stops the alert)
 * for [pageId], then [start] starts [handoff] (from [Handoff.intent]). [answer] returns false if the page ended
 * while the unlock was up: then nothing starts either. A missed page passes a null [pageId]: it has ended, so
 * there is nothing to answer, only the handoff. Returns true if the handoff started.
 */
suspend fun answerAndHandOff(
    pageId: String?,
    handoff: Intent,
    keyguard: KeyguardGate,
    answer: suspend (String) -> Boolean,
    start: (Intent) -> Unit
): Boolean {
    val unlocked = !keyguard.isLocked || keyguard.dismiss()
    val go = unlocked && (pageId == null || answer(pageId))
    if (go) start(handoff)
    return go
}
