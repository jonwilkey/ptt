package com.example.ptt.alert

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import com.example.ptt.R

/**
 * The notification channels. Android freezes a channel's sound, vibration and importance once it exists
 * (the user may change them, the app may not), so every attribute here is deliberate:
 *
 * - [PAGE_NORMAL]: high importance (heads-up), shown in full on the lock screen, no sound and no vibration:
 *   [AlertEngine] plays the sound and vibration itself so that the per-phone settings (ADR 0017) take effect.
 *   Does not bypass Do Not Disturb.
 * - [PAGE_URGENT]: the same, and it bypasses Do Not Disturb.
 * - [STATUS]: default importance, for the short messages (cancelled, missed, answered, failed, test).
 * - [QUIET]: low importance with no sound or vibration, for a page that was acknowledged (still answerable
 *   from the lock screen).
 * - [SERVICE]: low importance, for the foreground service's ongoing notice and background sync, so that a
 *   user who blocks that notice does not also hide acknowledged-but-answerable pages.
 *
 * The page channels are the "_v2" generation: the first generation carried sound and vibration, which
 * cannot be changed once a channel exists, so [create] deletes it.
 *
 * Android ignores bypass-DND on a channel created while the app lacks Do Not Disturb access, and the grant
 * comes after first launch (setup checklist). So [create] is repeated: at every app start, when the checklist
 * sees the access, and before each urgent notification; an app with the access can set the flag on an
 * existing channel the user has not locked.
 */
object AlertChannels {
    const val PAGE_NORMAL = "page_normal_v2"
    const val PAGE_URGENT = "page_urgent_v2"
    const val STATUS = "page_status"
    const val QUIET = "page_quiet"

    /** The "Update ready" notice of the self-updater (docs/protocol.md section 14.4). */
    const val UPDATE = "app_update"

    /** Foreground notices of [AlertService] and background sync; apart from [QUIET] so blocking them is harmless. */
    const val SERVICE = "alert_service"

    /** The first-generation page channels, which carried sound and vibration; deleted by [create]. */
    private val OLD_PAGE_CHANNELS = listOf("page_normal", "page_urgent")

    fun create(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        OLD_PAGE_CHANNELS.forEach { manager.deleteNotificationChannel(it) }
        manager.createNotificationChannels(
            listOf(normal(context), urgent(context), status(context), quiet(context), service(context), update(context))
        )
    }

    private fun normal(context: Context) = NotificationChannel(
        PAGE_NORMAL,
        context.getString(R.string.channel_page_normal),
        NotificationManager.IMPORTANCE_HIGH
    ).apply {
        description = context.getString(R.string.channel_page_normal_description)
        silent()
        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        setShowBadge(false)
    }

    private fun urgent(context: Context) = NotificationChannel(
        PAGE_URGENT,
        context.getString(R.string.channel_page_urgent),
        NotificationManager.IMPORTANCE_HIGH
    ).apply {
        description = context.getString(R.string.channel_page_urgent_description)
        setBypassDnd(true)
        silent()
        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        setShowBadge(false)
    }

    private fun NotificationChannel.silent() {
        setSound(
            null,
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
        )
        enableVibration(false)
    }

    private fun status(context: Context) = NotificationChannel(
        STATUS,
        context.getString(R.string.channel_status),
        NotificationManager.IMPORTANCE_DEFAULT
    ).apply {
        description = context.getString(R.string.channel_status_description)
        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
    }

    private fun service(context: Context) = NotificationChannel(
        SERVICE,
        context.getString(R.string.channel_service),
        NotificationManager.IMPORTANCE_LOW
    ).apply {
        description = context.getString(R.string.channel_service_description)
        setSound(null, null)
        enableVibration(false)
        setShowBadge(false)
    }

    private fun update(context: Context) = NotificationChannel(
        UPDATE,
        context.getString(R.string.channel_update),
        NotificationManager.IMPORTANCE_LOW
    ).apply {
        description = context.getString(R.string.channel_update_description)
        setSound(null, null)
        enableVibration(false)
        setShowBadge(false)
    }

    private fun quiet(context: Context) = NotificationChannel(
        QUIET,
        context.getString(R.string.channel_quiet),
        NotificationManager.IMPORTANCE_LOW
    ).apply {
        description = context.getString(R.string.channel_quiet_description)
        setSound(null, null)
        enableVibration(false)
        lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        setShowBadge(false)
    }
}
