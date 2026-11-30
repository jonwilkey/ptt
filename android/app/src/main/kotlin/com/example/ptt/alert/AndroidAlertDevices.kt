package com.example.ptt.alert

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.util.Log
import androidx.core.content.edit
import androidx.core.net.toUri
import com.example.ptt.R
import com.example.ptt.data.AlertSoundChoice
import kotlinx.coroutines.suspendCancellableCoroutine

private const val TAG = "AlertDevices"

/**
 * Plays one round of a page sound through `MediaPlayer` on the notification or alarm stream. A chosen sound
 * that cannot be opened or prepared falls back to the level's default (the system notification sound, or the
 * bundled urgent tone).
 */
class AndroidAlertSound(private val context: Context) : AlertSound {
    override suspend fun playOnce(sound: AlertSoundChoice, usage: AlertSoundUsage) {
        if (sound == AlertSoundChoice.Off) return
        val attributes = AudioAttributes.Builder()
            .setUsage(
                if (usage == AlertSoundUsage.ALARM) AudioAttributes.USAGE_ALARM else AudioAttributes.USAGE_NOTIFICATION
            )
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        if (sound is AlertSoundChoice.Custom && play(create(sound.uri.toUri(), attributes))) return
        if (sound is AlertSoundChoice.Custom) Log.w(TAG, "chosen $usage sound failed; using the default")
        play(
            when (usage) {
                AlertSoundUsage.ALARM ->
                    MediaPlayer.create(context, R.raw.urgent_tone, attributes, AudioManager.AUDIO_SESSION_ID_GENERATE)

                AlertSoundUsage.NOTIFICATION -> create(Settings.System.DEFAULT_NOTIFICATION_URI, attributes)
            }
        )
    }

    @Suppress("TooGenericExceptionCaught")
    private fun create(uri: Uri, attributes: AudioAttributes): MediaPlayer? = try {
        MediaPlayer.create(context, uri, null, attributes, AudioManager.AUDIO_SESSION_ID_GENERATE)
    } catch (e: Exception) {
        Log.w(TAG, "sound could not be opened: ${e.javaClass.simpleName}")
        null
    }

    /** Plays [player] to its end; false when there is no player or it errors before finishing. */
    private suspend fun play(player: MediaPlayer?): Boolean {
        if (player == null) return false
        return suspendCancellableCoroutine { continuation ->
            val finish = { ok: Boolean ->
                player.release()
                if (continuation.isActive) continuation.resume(ok) { _, _, _ -> }
            }
            player.setOnCompletionListener { finish(true) }
            player.setOnErrorListener { _, _, _ ->
                finish(false)
                true
            }
            continuation.invokeOnCancellation { player.release() }
            // Preparing the player cannot be cancelled: if the round was cancelled meanwhile, the line above
            // has already released it, and starting a released player throws.
            if (!continuation.isActive) return@suspendCancellableCoroutine
            try {
                player.start()
            } catch (e: IllegalStateException) {
                Log.w(TAG, "sound could not be started: ${e.javaClass.simpleName}")
                finish(false)
            }
        }
    }
}

/** Page vibration on the alarm usage, so silent mode does not mute it. */
class AndroidAlertVibrator(context: Context) : AlertVibrator {
    private val vibrator: Vibrator? = context.getSystemService(Vibrator::class.java)
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build()

    @Suppress("DEPRECATION")
    override fun start(pattern: LongArray) {
        if (pattern.isEmpty()) return
        vibrator?.vibrate(VibrationEffect.createWaveform(pattern, 0), attributes)
    }

    override fun stop() {
        vibrator?.cancel()
    }

    @Suppress("DEPRECATION")
    override fun pulse(pattern: LongArray) {
        if (pattern.isEmpty()) return
        vibrator?.vibrate(VibrationEffect.createWaveform(pattern, -1), attributes)
    }
}

/** Silent ringer, or Do Not Disturb filtering notifications: the channel then neither sounds nor vibrates. */
class AndroidRingerState(private val context: Context) : RingerState {
    override fun quiet(): Boolean {
        val silent = context.getSystemService(AudioManager::class.java)?.ringerMode == AudioManager.RINGER_MODE_SILENT
        val filter = context.getSystemService(NotificationManager::class.java)?.currentInterruptionFilter
        val filtering = filter != null &&
            filter != NotificationManager.INTERRUPTION_FILTER_ALL &&
            filter != NotificationManager.INTERRUPTION_FILTER_UNKNOWN
        return silent || filtering
    }
}

class AndroidAlarmVolume(context: Context) : AlarmVolume {
    private val audio: AudioManager? = context.getSystemService(AudioManager::class.java)

    private val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    override var pending: Int?
        get() = prefs.getInt(KEY_PENDING, NONE).takeIf { it >= 0 }
        // commit(), not apply(): the value must be on disk before the volume is raised.
        set(value) = prefs.edit(commit = true) {
            if (value ==
                null
            ) {
                remove(KEY_PENDING)
            } else {
                putInt(KEY_PENDING, value)
            }
        }

    override fun current(): Int = audio?.getStreamVolume(AudioManager.STREAM_ALARM) ?: 0

    override fun max(): Int = audio?.getStreamMaxVolume(AudioManager.STREAM_ALARM) ?: 0

    override fun set(volume: Int) {
        try {
            audio?.setStreamVolume(AudioManager.STREAM_ALARM, volume, 0)
        } catch (_: SecurityException) {
            // Do Not Disturb policy can refuse volume changes until the user grants access (checklist item).
            Log.w(TAG, "alarm volume change refused")
        }
    }

    private companion object {
        const val PREFS = "alert_state"
        const val KEY_PENDING = "pending_alarm_volume"
        const val NONE = -1
    }
}

class AndroidAlertWakeLock(context: Context) : AlertWakeLock {
    private val lock: PowerManager.WakeLock? = context.getSystemService(PowerManager::class.java)
        ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "ptt:alert")
        ?.apply { setReferenceCounted(false) }

    override fun acquire(timeoutMs: Long) {
        lock?.acquire(timeoutMs)
    }

    override fun release() {
        lock?.takeIf { it.isHeld }?.release()
    }
}

/** Starts [AlertService] as a foreground service (allowed because it is called while handling a high-priority push). */
class AndroidAlertServiceControl(private val context: Context) : AlertServiceControl {
    override fun start() {
        try {
            context.startForegroundService(Intent(context, AlertService::class.java))
        } catch (e: IllegalStateException) {
            // Background-start restrictions: the notification still alerts, the tone and loop do not.
            Log.w(TAG, "alert service could not start: ${e.javaClass.simpleName}")
        }
    }

    /**
     * The service stops itself. A stopService call while a start is still pending (the service not yet created)
     * can end in "did not call startForeground"; a pending start finds nothing ringing in `onStartCommand`
     * and stops itself there.
     */
    override fun stop() {
        AlertService.current?.stopSelf()
    }

    override fun refresh(top: IncomingPage?) {
        AlertService.current?.showNotice(top)
    }
}
