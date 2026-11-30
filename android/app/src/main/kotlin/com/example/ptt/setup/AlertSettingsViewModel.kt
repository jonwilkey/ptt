package com.example.ptt.setup

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.example.ptt.data.AlertSettings
import com.example.ptt.data.AlertSoundChoice
import com.example.ptt.data.AlertVibration
import com.example.ptt.data.NormalRepeat
import com.example.ptt.data.SettingsRepository
import com.example.ptt.data.UrgentGap
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

enum class AlertLevel { NORMAL, URGENT }

/** Why a settings change was refused; shown inline on the screen. */
enum class AlertMessage { URGENT_SILENT, SOUND_UNUSABLE, PERMISSION_DENIED }

/** Whether the app can open a picked sound's URI. */
enum class SoundAccess { READABLE, NEEDS_PERMISSION, UNUSABLE }

/** The seam over "can this app read this sound", so tests need no content provider. */
interface SoundReader {
    /** The runtime permission that makes user-added sounds readable on this Android version. */
    val permission: String

    fun check(uri: String): SoundAccess
}

/**
 * Test-opens the URI the way the alert service will. Built-in sounds open without a permission; sounds the
 * user added need the media-read permission.
 */
class AndroidSoundReader(private val context: Context) : SoundReader {
    override val permission: String =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }

    override fun check(uri: String): SoundAccess = try {
        val file = context.contentResolver.openAssetFileDescriptor(uri.toUri(), "r")
        if (file == null) {
            SoundAccess.UNUSABLE
        } else {
            file.close()
            SoundAccess.READABLE
        }
    } catch (_: SecurityException) {
        val granted = ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
        if (granted) SoundAccess.UNUSABLE else SoundAccess.NEEDS_PERMISSION
    } catch (_: Exception) {
        SoundAccess.UNUSABLE
    }
}

/** [message] is the last refusal; [permissionRequest] is a permission the screen should ask for now. */
data class AlertUi(val message: AlertMessage? = null, val permissionRequest: String? = null)

/** Drives Settings: Alerts (ADR 0017). Urgent sound Off together with vibration Off is never stored. */
@Suppress("TooManyFunctions")
@HiltViewModel
class AlertSettingsViewModel @Inject constructor(
    private val repository: SettingsRepository,
    private val reader: SoundReader
) : ViewModel() {
    val settings: StateFlow<AlertSettings> =
        repository.alertSettings.stateIn(viewModelScope, SharingStarted.Eagerly, AlertSettings())

    private val _ui = MutableStateFlow(AlertUi())
    val ui: StateFlow<AlertUi> = _ui

    private var pending: Pair<AlertLevel, String>? = null

    fun setNormalVibration(value: AlertVibration) = change { repository.setNormalVibration(value) }

    fun setNormalRepeat(value: NormalRepeat) = change { repository.setNormalRepeat(value) }

    fun setUrgentGap(value: UrgentGap) = change { repository.setUrgentGap(value) }

    fun setUrgentVibration(value: AlertVibration) {
        viewModelScope.launch {
            if (value == AlertVibration.OFF && repository.alertSettings.first().urgentSound == AlertSoundChoice.Off) {
                _ui.value = AlertUi(AlertMessage.URGENT_SILENT)
            } else {
                _ui.value = AlertUi()
                repository.setUrgentVibration(value)
            }
        }
    }

    /** A sound chosen in Android's picker. A user-added sound is stored only if this app can open it. */
    fun soundPicked(level: AlertLevel, choice: AlertSoundChoice) {
        viewModelScope.launch {
            if (choice is AlertSoundChoice.Custom) {
                when (withContext(Dispatchers.IO) { reader.check(choice.uri) }) {
                    SoundAccess.READABLE -> store(level, choice)

                    SoundAccess.NEEDS_PERMISSION -> {
                        pending = level to choice.uri
                        _ui.value = AlertUi(permissionRequest = reader.permission)
                    }

                    SoundAccess.UNUSABLE -> _ui.value = AlertUi(AlertMessage.SOUND_UNUSABLE)
                }
            } else {
                store(level, choice)
            }
        }
    }

    /** True when the app can open [uri] now; runs the check off the main thread. */
    suspend fun isReadable(uri: String): Boolean =
        withContext(Dispatchers.IO) { reader.check(uri) } == SoundAccess.READABLE

    /** The screen has started the permission request. */
    fun permissionRequested() = _ui.update { it.copy(permissionRequest = null) }

    /** The result of the media-read permission request; a granted one retries the pending pick once. */
    fun permissionResult(granted: Boolean) {
        val (level, uri) = pending ?: return
        pending = null
        viewModelScope.launch {
            if (!granted) {
                _ui.value = AlertUi(AlertMessage.PERMISSION_DENIED)
            } else if (withContext(Dispatchers.IO) { reader.check(uri) } == SoundAccess.READABLE) {
                store(level, AlertSoundChoice.Custom(uri))
            } else {
                _ui.value = AlertUi(AlertMessage.SOUND_UNUSABLE)
            }
        }
    }

    /**
     * The screen was entered or left: drop any refusal message. `pending` is kept: the activity can be
     * recreated while the permission dialog is up, and its result must still find the pick. A stale
     * value is harmless (only the permission launcher calls [permissionResult]; the next pick overwrites it).
     */
    fun clearUi() {
        _ui.value = AlertUi()
    }

    fun resetToDefaults() {
        val defaults = AlertSettings()
        change {
            repository.setNormalSound(defaults.normalSound)
            repository.setNormalVibration(defaults.normalVibration)
            repository.setNormalRepeat(defaults.normalRepeat)
            repository.setUrgentSound(defaults.urgentSound)
            repository.setUrgentVibration(defaults.urgentVibration)
            repository.setUrgentGap(defaults.urgentGap)
        }
    }

    private suspend fun store(level: AlertLevel, choice: AlertSoundChoice) {
        if (level == AlertLevel.NORMAL) {
            _ui.value = AlertUi()
            repository.setNormalSound(choice)
        } else if (choice == AlertSoundChoice.Off &&
            repository.alertSettings.first().urgentVibration == AlertVibration.OFF
        ) {
            _ui.value = AlertUi(AlertMessage.URGENT_SILENT)
        } else {
            _ui.value = AlertUi()
            repository.setUrgentSound(choice)
        }
    }

    private fun change(write: suspend () -> Unit) {
        _ui.value = AlertUi()
        viewModelScope.launch { write() }
    }
}
