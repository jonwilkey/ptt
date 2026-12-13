// The chooser's options and rule live beside the screen that shows them.
@file:Suppress("MatchingDeclarationName")

package com.example.ptt.handoff

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.example.ptt.R
import com.example.ptt.crypto.EnvelopePayload
import com.example.ptt.crypto.PageKind
import com.example.ptt.crypto.Roster

/** Which of the chooser's buttons work for one person (ADR 0022). Talk always does. */
data class ChooserOptions(val talk: Boolean = true, val call: Boolean, val text: Boolean)

/**
 * The chooser's rule: Call and Text need a phone number in the verified [roster] for both [toUser] and the
 * sender's own [selfUser] (the receiver calls or texts the sender back; the sender's number is how they know it).
 */
fun chooserOptions(roster: Roster, selfUser: String, toUser: String): ChooserOptions {
    val numbers = roster.phoneOf(toUser) != null && roster.phoneOf(selfUser) != null
    return ChooserOptions(call = numbers, text = numbers)
}

/**
 * A card over a dimmed scrim, as a dialog: how the chooser (and the send entry point's other states) are shown on
 * the Family screen and over the home screen alike, so the two cannot drift. [onDismiss] is Back or a tap outside.
 */
@Composable
fun ChooserCard(onDismiss: () -> Unit, content: @Composable () -> Unit) {
    Dialog(onDismissRequest = onDismiss) {
        Surface(shape = MaterialTheme.shapes.extraLarge) { content() }
    }
}

/** [ChooserScreen] in its [ChooserCard]. */
@Composable
fun ChooserDialog(
    name: String?,
    level: String,
    options: ChooserOptions,
    onChoose: (PageKind) -> Unit,
    onClose: () -> Unit
) = ChooserCard(onClose) { ChooserScreen(name, level, options, onChoose, onClose) }

/** The Talk / Call / Text chooser for a [level] page to [name] (null if unknown). */
@Composable
fun ChooserScreen(
    name: String?,
    level: String,
    options: ChooserOptions,
    onChoose: (PageKind) -> Unit,
    onClose: () -> Unit
) {
    Column(
        Modifier.fillMaxWidth().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Text(title(name, level), style = MaterialTheme.typography.headlineSmall)
        ChoiceButton(R.string.chooser_talk, options.talk) { onChoose(PageKind.TALK) }
        ChoiceButton(R.string.chooser_call, options.call) { onChoose(PageKind.CALL) }
        ChoiceButton(R.string.chooser_text, options.text) { onChoose(PageKind.TEXT) }
        if (!options.call || !options.text) {
            Text(stringResource(R.string.chooser_no_numbers), style = MaterialTheme.typography.bodyMedium)
        }
        TextButton(onClick = onClose) { Text(stringResource(R.string.devices_cancel)) }
    }
}

/**
 * "End the current page?", asked before a new page replaces the live one with [peerName] (null if unknown): the
 * one wording for the Family screen, the send entry point and the compose screen.
 */
@Composable
fun EndPageDialog(peerName: String?, onConfirm: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.family_confirm_title)) },
        text = {
            Text(
                if (peerName != null) {
                    stringResource(R.string.family_confirm_text, peerName)
                } else {
                    stringResource(R.string.family_confirm_text_unknown)
                }
            )
        },
        confirmButton = { TextButton(onClick = onConfirm) { Text(stringResource(R.string.family_confirm_yes)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.devices_cancel)) } }
    )
}

@Composable
private fun title(name: String?, level: String): String {
    val urgent = level == EnvelopePayload.LEVEL_URGENT
    return when {
        name == null && urgent -> stringResource(R.string.talk_urgent_page)
        name == null -> stringResource(R.string.family_page)
        urgent -> stringResource(R.string.family_urgent_to, name)
        else -> stringResource(R.string.family_page_to, name)
    }
}

@Composable
private fun ChoiceButton(label: Int, enabled: Boolean, onClick: () -> Unit) {
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = Modifier.fillMaxWidth().heightIn(min = 72.dp)
    ) { Text(stringResource(label), style = MaterialTheme.typography.titleLarge) }
}
