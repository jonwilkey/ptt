package com.example.ptt.handoff

import android.content.Intent
import android.net.Uri
import androidx.core.net.toUri
import com.example.ptt.alert.AlertEngine
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.Roster
import com.example.ptt.push.SessionKeys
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
 * again). A call or text page ends with its answer (protocol section 8) and no session follows, so its session
 * key goes at once: the answered row is then an orphan the next page replaces (ActivePageRules) instead of
 * blocking it for 16 minutes.
 */
class HandoffAnswerer @Inject constructor(private val engine: AlertEngine, private val sessionKeys: SessionKeys) {
    suspend fun answer(pageId: String) {
        engine.answer(pageId)
        sessionKeys.clear(pageId)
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
 * for [pageId], then [start] starts [handoff] (from [Handoff.intent]). A missed page passes a null [pageId]: it
 * has ended, so there is nothing to answer, only the handoff. Returns true if the handoff started.
 */
suspend fun answerAndHandOff(
    pageId: String?,
    handoff: Intent,
    keyguard: KeyguardGate,
    answer: suspend (String) -> Unit,
    start: (Intent) -> Unit
): Boolean {
    if (keyguard.isLocked && !keyguard.dismiss()) return false
    if (pageId != null) answer(pageId)
    start(handoff)
    return true
}
