package com.example.ptt.talk

import androidx.annotation.StringRes
import com.example.ptt.R
import com.example.ptt.crypto.PageKind

/** What a send attempt means for the screen that made it; shared by the Family screen and the send entry point. */
sealed interface SendOutcome {
    /** The page was stored and queued: open the sender's screen for it (the talk or the status screen, by [kind]). */
    data class Open(val pageId: String, val kind: PageKind = PageKind.TALK) : SendOutcome

    /** A live page holds the slot (with [peerName], if known): ask before ending it. */
    data class Ask(val peerName: String?) : SendOutcome

    /** The app is too old to send pages: show the "Update required" screen. */
    data object UpdateRequired : SendOutcome

    /** Nothing was sent; [name] fills the message's `%1$s`, if it has one. */
    data class Message(@StringRes val res: Int, val name: String? = null) : SendOutcome
}

/** Sends a [level] page of [kind] to [userId] (called [name]) and turns the [SendResult] into a [SendOutcome]. */
internal suspend fun PageSender.attempt(
    userId: String,
    name: String?,
    level: String,
    endCurrent: Boolean,
    kind: PageKind = PageKind.TALK
): SendOutcome = when (val result = send(userId, level, kind, endCurrent)) {
    is SendResult.Sent -> SendOutcome.Open(result.pageId, kind)
    is SendResult.Busy -> SendOutcome.Ask(result.peerName)
    SendResult.UpdateRequired -> SendOutcome.UpdateRequired
    SendResult.NoDevices -> SendOutcome.Message(R.string.family_no_phones, name)
    else -> SendOutcome.Message(result.failureMessage())
}
