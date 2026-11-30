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
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.hilt.lifecycle.viewmodel.compose.hiltViewModel
import com.example.ptt.R
import com.example.ptt.data.AlertSoundChoice
import com.example.ptt.data.AlertVibration
import com.example.ptt.data.NormalRepeat
import com.example.ptt.data.UrgentGap

/** Settings: Alerts (ADR 0017): sound, vibration and repeat for normal and urgent pages on this phone. */
@Composable
fun AlertSettingsScreen(onBack: () -> Unit, viewModel: AlertSettingsViewModel = hiltViewModel()) {
    val settings by viewModel.settings.collectAsState()
    val ui by viewModel.ui.collectAsState()
    val context = LocalContext.current

    // The level whose picker is open; survives the picker activity and process death.
    var pickerLevel by rememberSaveable { mutableStateOf<String?>(null) }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val level = pickerLevel?.let { AlertLevel.valueOf(it) }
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
        pickerLevel = level.name
        val current = if (level == AlertLevel.NORMAL) settings.normalSound else settings.urgentSound
        picker.launch(pickerIntent(context, level, current))
    }

    Column(
        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Text(stringResource(R.string.alerts_title), style = MaterialTheme.typography.headlineMedium)
        Text(stringResource(R.string.alerts_intro))

        Heading(R.string.alerts_normal_heading)
        SoundRow(
            choice = settings.normalSound,
            changeLabel = R.string.alerts_change_normal_sound,
            onChange = { openPicker(AlertLevel.NORMAL) }
        )
        VibrationRow(settings.normalVibration, viewModel::setNormalVibration)
        Choice(
            title = R.string.alerts_repeat,
            options = listOf(
                NormalRepeat.ONCE to R.string.alerts_repeat_once,
                NormalRepeat.EVERY_15_S to R.string.alerts_repeat_15,
                NormalRepeat.EVERY_30_S to R.string.alerts_repeat_30,
                NormalRepeat.EVERY_60_S to R.string.alerts_repeat_60
            ),
            selected = settings.normalRepeat,
            onSelect = viewModel::setNormalRepeat
        )

        Heading(R.string.alerts_urgent_heading)
        SoundRow(
            choice = settings.urgentSound,
            changeLabel = R.string.alerts_change_urgent_sound,
            onChange = { openPicker(AlertLevel.URGENT) }
        )
        VibrationRow(settings.urgentVibration, viewModel::setUrgentVibration)
        Choice(
            title = R.string.alerts_gap,
            options = listOf(
                UrgentGap.NONE to R.string.alerts_gap_none,
                UrgentGap.S3 to R.string.alerts_gap_3,
                UrgentGap.S10 to R.string.alerts_gap_10
            ),
            selected = settings.urgentGap,
            onSelect = viewModel::setUrgentGap
        )
        Text(stringResource(R.string.alerts_urgent_fixed), style = MaterialTheme.typography.bodySmall)

        ui.message?.let {
            val text = when (it) {
                AlertMessage.URGENT_SILENT -> R.string.alerts_urgent_silent
                AlertMessage.SOUND_UNUSABLE -> R.string.alerts_sound_unusable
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
private fun SoundRow(choice: AlertSoundChoice, @StringRes changeLabel: Int, onChange: () -> Unit) {
    val context = LocalContext.current
    val title = when (choice) {
        AlertSoundChoice.Off -> stringResource(R.string.alerts_sound_off)
        AlertSoundChoice.Default -> stringResource(R.string.alerts_sound_default)
        is AlertSoundChoice.Custom -> soundTitle(context, choice.uri) ?: stringResource(R.string.alerts_sound_custom)
    }
    Text(stringResource(R.string.alerts_sound, title), style = MaterialTheme.typography.bodyLarge)
    Button(onClick = onChange) { Text(stringResource(changeLabel)) }
}

@Composable
private fun VibrationRow(selected: AlertVibration, onSelect: (AlertVibration) -> Unit) {
    Choice(
        title = R.string.alerts_vibration,
        options = listOf(
            AlertVibration.OFF to R.string.alerts_vibration_off,
            AlertVibration.SHORT to R.string.alerts_vibration_short,
            AlertVibration.LONG to R.string.alerts_vibration_long
        ),
        selected = selected,
        onSelect = onSelect
    )
}

@Composable
private fun <T> Choice(@StringRes title: Int, options: List<Pair<T, Int>>, selected: T, onSelect: (T) -> Unit) {
    Text(stringResource(title), style = MaterialTheme.typography.bodyLarge)
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        options.forEachIndexed { index, (value, label) ->
            SegmentedButton(
                selected = value == selected,
                onClick = { onSelect(value) },
                shape = SegmentedButtonDefaults.itemShape(index, options.size)
            ) {
                Text(stringResource(label))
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
