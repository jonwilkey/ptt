@file:Suppress("TooManyFunctions")

package com.example.ptt.setup

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.hilt.lifecycle.viewmodel.compose.hiltViewModel
import com.example.ptt.R
import com.example.ptt.data.AlertSettings
import com.example.ptt.data.AlertSoundChoice
import com.example.ptt.data.AlertVibration
import com.example.ptt.data.NormalRepeat
import com.example.ptt.data.UrgentGap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Settings: Alerts (ADR 0017): sound, vibration and repeat for normal and urgent pages on this phone. */
@Composable
fun AlertSettingsScreen(onBack: () -> Unit, viewModel: AlertSettingsViewModel = hiltViewModel()) {
    val settings by viewModel.settings.collectAsState()
    val ui by viewModel.ui.collectAsState()
    val context = LocalContext.current

    // The level whose picker is open; survives the picker activity and process death.
    var pickerLevel by rememberSaveable { mutableStateOf<AlertLevel?>(null) }

    // The ViewModel is activity-scoped and outlives this screen: start and end with a clean message.
    DisposableEffect(viewModel) {
        viewModel.clearUi()
        onDispose { viewModel.clearUi() }
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val level = pickerLevel
        pickerLevel = null
        if (level != null && result.resultCode == Activity.RESULT_OK && result.data != null) {
            val picked = pickedUri(result.data)
            viewModel.soundPicked(level, toChoice(context, level, picked))
        }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        viewModel.permissionResult(granted)
    }
    LaunchedEffect(ui.permissionRequest) {
        ui.permissionRequest?.let {
            viewModel.permissionRequested()
            permission.launch(it)
        }
    }

    fun openPicker(level: AlertLevel) {
        pickerLevel = level
        val current = if (level == AlertLevel.NORMAL) settings.normalSound else settings.urgentSound
        picker.launch(pickerIntent(context, level, current))
    }

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Text(stringResource(R.string.alerts_title), style = MaterialTheme.typography.headlineMedium)
        Text(stringResource(R.string.alerts_intro))

        NormalSection(settings, viewModel) { openPicker(AlertLevel.NORMAL) }
        UrgentSection(settings, viewModel) { openPicker(AlertLevel.URGENT) }
        Text(stringResource(R.string.alerts_urgent_fixed), style = MaterialTheme.typography.bodySmall)

        ui.message?.let {
            val text = when (it) {
                AlertMessage.URGENT_SILENT -> R.string.alerts_urgent_silent
                AlertMessage.SOUND_UNUSABLE -> R.string.alerts_sound_unusable
                AlertMessage.PERMISSION_DENIED -> R.string.alerts_permission_denied
            }
            Text(stringResource(text), color = MaterialTheme.colorScheme.error)
        }

        OutlinedButton(onClick = viewModel::resetToDefaults) { Text(stringResource(R.string.alerts_reset)) }
        TextButton(onClick = onBack) { Text(stringResource(R.string.back)) }
    }
}

@Composable
private fun Heading(@StringRes text: Int) {
    Text(stringResource(text), style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(top = 12.dp))
}

@Composable
private fun NormalSection(settings: AlertSettings, viewModel: AlertSettingsViewModel, onChoose: () -> Unit) {
    Heading(R.string.alerts_normal_heading)
    SoundRow(
        choice = settings.normalSound,
        description = R.string.alerts_cd_normal_sound,
        isReadable = viewModel::isReadable,
        onSelect = { viewModel.soundPicked(AlertLevel.NORMAL, it) },
        onChoose = onChoose
    )
    VibrationRow(R.string.alerts_cd_normal_vibration, settings.normalVibration, viewModel::setNormalVibration)
    Choice(
        title = R.string.alerts_repeat,
        description = R.string.alerts_cd_normal_repeat,
        options = listOf(
            NormalRepeat.ONCE to R.string.alerts_repeat_once,
            NormalRepeat.EVERY_15_S to R.string.alerts_repeat_15,
            NormalRepeat.EVERY_30_S to R.string.alerts_repeat_30,
            NormalRepeat.EVERY_60_S to R.string.alerts_repeat_60
        ),
        selected = settings.normalRepeat,
        onSelect = viewModel::setNormalRepeat
    )
}

@Composable
private fun UrgentSection(settings: AlertSettings, viewModel: AlertSettingsViewModel, onChoose: () -> Unit) {
    Heading(R.string.alerts_urgent_heading)
    SoundRow(
        choice = settings.urgentSound,
        description = R.string.alerts_cd_urgent_sound,
        isReadable = viewModel::isReadable,
        onSelect = { viewModel.soundPicked(AlertLevel.URGENT, it) },
        onChoose = onChoose
    )
    VibrationRow(R.string.alerts_cd_urgent_vibration, settings.urgentVibration, viewModel::setUrgentVibration)
    Choice(
        title = R.string.alerts_gap,
        description = R.string.alerts_cd_urgent_gap,
        options = listOf(
            UrgentGap.NONE to R.string.alerts_gap_none,
            UrgentGap.S3 to R.string.alerts_gap_3,
            UrgentGap.S10 to R.string.alerts_gap_10
        ),
        selected = settings.urgentGap,
        onSelect = viewModel::setUrgentGap
    )
}

private enum class SoundSegment { OFF, DEFAULT, CHOOSE }

/** Off and Default are stored in-app ([onSelect]); Choose... opens Android's picker ([onChoose]). */
@Composable
private fun SoundRow(
    choice: AlertSoundChoice,
    @StringRes description: Int,
    isReadable: suspend (String) -> Boolean,
    onSelect: (AlertSoundChoice) -> Unit,
    onChoose: () -> Unit
) {
    val context = LocalContext.current
    val unavailable = stringResource(R.string.alerts_sound_unavailable)
    val custom = stringResource(R.string.alerts_sound_custom)
    val title = when (choice) {
        AlertSoundChoice.Off -> stringResource(R.string.alerts_sound_off)

        AlertSoundChoice.Default -> stringResource(R.string.alerts_sound_default)

        is AlertSoundChoice.Custom -> {
            val uri = choice.uri
            // The title is a ContentResolver query: off the main thread, once per URI.
            // key(uri) resets the holder so the previous title does not linger.
            key(uri) {
                val resolved by produceState<String?>(null, uri) {
                    value = withContext(Dispatchers.IO) {
                        if (isReadable(uri)) soundTitle(context, uri) ?: custom else unavailable
                    }
                }
                resolved ?: custom
            }
        }
    }
    Text(stringResource(R.string.alerts_sound, title), style = MaterialTheme.typography.bodyLarge)
    Choice(
        title = null,
        description = description,
        options = listOf(
            SoundSegment.OFF to R.string.alerts_sound_off,
            SoundSegment.DEFAULT to R.string.alerts_sound_default,
            SoundSegment.CHOOSE to R.string.alerts_sound_choose
        ),
        selected = when (choice) {
            AlertSoundChoice.Off -> SoundSegment.OFF
            AlertSoundChoice.Default -> SoundSegment.DEFAULT
            is AlertSoundChoice.Custom -> SoundSegment.CHOOSE
        },
        onSelect = {
            when (it) {
                SoundSegment.OFF -> onSelect(AlertSoundChoice.Off)
                SoundSegment.DEFAULT -> onSelect(AlertSoundChoice.Default)
                SoundSegment.CHOOSE -> onChoose()
            }
        }
    )
}

@Composable
private fun VibrationRow(@StringRes description: Int, selected: AlertVibration, onSelect: (AlertVibration) -> Unit) {
    Choice(
        title = R.string.alerts_vibration,
        description = description,
        options = listOf(
            AlertVibration.OFF to R.string.alerts_vibration_off,
            AlertVibration.SHORT to R.string.alerts_vibration_short,
            AlertVibration.LONG to R.string.alerts_vibration_long
        ),
        selected = selected,
        onSelect = onSelect
    )
}

/** A segmented row; each segment's description is [description] filled with its label ("Urgent vibration: Off"). */
@Composable
private fun <T> Choice(
    @StringRes title: Int?,
    @StringRes description: Int,
    options: List<Pair<T, Int>>,
    selected: T,
    onSelect: (T) -> Unit
) {
    if (title != null) Text(stringResource(title), style = MaterialTheme.typography.bodyLarge)
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        options.forEachIndexed { index, (value, label) ->
            val text = stringResource(label)
            val described = stringResource(description, text)
            SegmentedButton(
                selected = value == selected,
                onClick = { onSelect(value) },
                shape = SegmentedButtonDefaults.itemShape(index, options.size),
                modifier = Modifier.semantics { contentDescription = described }
            ) {
                Text(text)
            }
        }
    }
}

private fun defaultUri(context: Context, level: AlertLevel): Uri = if (level == AlertLevel.NORMAL) {
    Settings.System.DEFAULT_NOTIFICATION_URI
} else {
    "android.resource://${context.packageName}/${R.raw.urgent_tone}".toUri()
}

private fun pickerIntent(context: Context, level: AlertLevel, current: AlertSoundChoice): Intent {
    val default = defaultUri(context, level)
    val existing: Uri? = when (current) {
        AlertSoundChoice.Off -> null
        AlertSoundChoice.Default -> default
        is AlertSoundChoice.Custom -> current.uri.toUri()
    }
    val (type, title) = if (level == AlertLevel.NORMAL) {
        RingtoneManager.TYPE_NOTIFICATION to R.string.alerts_picker_normal_title
    } else {
        RingtoneManager.TYPE_ALARM to R.string.alerts_picker_urgent_title
    }
    return Intent(RingtoneManager.ACTION_RINGTONE_PICKER)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_TYPE, type)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_DEFAULT, true)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_DEFAULT_URI, default)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_SHOW_SILENT, true)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_EXISTING_URI, existing)
        .putExtra(RingtoneManager.EXTRA_RINGTONE_TITLE, context.getString(title))
}

@Suppress("DEPRECATION")
private fun pickedUri(data: Intent?): Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
    data?.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI, Uri::class.java)
} else {
    data?.getParcelableExtra(RingtoneManager.EXTRA_RINGTONE_PICKED_URI)
}

/** The picker's answer: no URI is silent (Off), the level's default URI is Default, anything else is Custom. */
private fun toChoice(context: Context, level: AlertLevel, picked: Uri?): AlertSoundChoice = when (picked) {
    null -> AlertSoundChoice.Off
    defaultUri(context, level) -> AlertSoundChoice.Default
    else -> AlertSoundChoice.Custom(picked.toString())
}

/** The sound's display title, or null when it cannot be read. */
private fun soundTitle(context: Context, uri: String): String? = try {
    RingtoneManager.getRingtone(context, uri.toUri())?.getTitle(context)?.takeIf { it.isNotBlank() }
} catch (_: Exception) {
    null
}
