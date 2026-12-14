package com.example.ptt.setup

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.annotation.StringRes
import androidx.core.net.toUri
import com.example.ptt.R
import com.example.ptt.alert.AlertChannels
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * The rows of the spec's "Permissions and setup checklist" table. [wireKey] is the stable snake_case key
 * under which a pass/fail is reported in `PUT /v1/devices/me` `checklist`; it is null for rows that
 * are never reported (informational rows and the OEM row, which cannot be checked). Never rename a key.
 */
enum class ChecklistItem(
    val wireKey: String?,
    @StringRes val title: Int,
    @StringRes val why: Int,
    /** Set for a row that asks for its runtime permission itself, not through a settings page. */
    val asks: AskedPermission? = null
) {
    NOTIFICATIONS("notifications", R.string.check_notifications, R.string.check_notifications_why),
    LOCK_SCREEN("lock_screen", R.string.check_lock_screen, R.string.check_lock_screen_why),
    MICROPHONE("microphone", R.string.check_microphone, R.string.check_microphone_why),
    FULL_SCREEN("full_screen", R.string.check_full_screen, R.string.check_full_screen_why),
    DND_ACCESS("dnd_access", R.string.check_dnd, R.string.check_dnd_why),

    /** Not reported to the server: it is derived from the DND grant and the channel the app owns. */
    URGENT_CHANNEL(null, R.string.check_urgent_channel, R.string.check_urgent_channel_why),
    BATTERY("battery", R.string.check_battery, R.string.check_battery_why),
    OEM_BACKGROUND(null, R.string.check_oem, R.string.check_oem_why),
    INSTALL_PACKAGES("install_packages", R.string.check_install, R.string.check_install_why),

    /** Asked for from the row itself; [ChecklistRow.permission] says whether Android restricted it (ADR 0022). */
    CALL_PHONE("call_phone", R.string.check_call_phone, R.string.check_call_phone_why, AskedPermission.CALL_PHONE),

    /** As [CALL_PHONE]: sending a text page's message. */
    SEND_SMS("send_sms", R.string.check_send_sms, R.string.check_send_sms_why, AskedPermission.SEND_SMS),
    FOREGROUND_SERVICES(null, R.string.check_fgs, R.string.check_fgs_why)
}

/**
 * A runtime permission a checklist row asks for itself (ADR 0022), and the row's line for each state that is not
 * granted. Android 13 and later may refuse either as a restricted setting for an app installed from an APK file.
 */
enum class AskedPermission(
    val permission: String,
    @StringRes val notAsked: Int,
    @StringRes val denied: Int,
    @StringRes val restricted: Int
) {
    CALL_PHONE(
        Manifest.permission.CALL_PHONE,
        R.string.check_permission_not_asked,
        R.string.check_call_phone_denied,
        R.string.check_call_phone_restricted
    ),
    SEND_SMS(
        Manifest.permission.SEND_SMS,
        R.string.check_permission_not_asked,
        R.string.check_send_sms_denied,
        R.string.check_send_sms_restricted
    )
}

enum class RowStatus {
    /** Checked and fine (green). */
    PASS,

    /** Checked and not fine (red). */
    FAIL,

    /** Android cannot report this reliably: the user has to look (neither green nor red). */
    UNKNOWN,

    /** Informational, or nothing to do on this phone (neither green nor red). */
    INFO
}

/** [permission] is set for a row the checklist requests itself, so the screen can say why it is red. */
data class ChecklistRow(
    val item: ChecklistItem,
    val status: RowStatus,
    val oem: List<OemSetting> = emptyList(),
    val permission: PermissionState? = null
)

data class ChecklistState(val rows: List<ChecklistRow>) {
    /** True when any checked row is red. Rows that cannot be checked never raise the badge. */
    val hasFailures: Boolean get() = rows.any { it.status == RowStatus.FAIL }

    /**
     * What is reported to the server: snake_case key to pass/fail, booleans only, for rows that were
     * actually checked. Unverifiable and informational rows are left out (never reported as true).
     */
    fun serverMap(): Map<String, Boolean> = rows.mapNotNull { row ->
        val key = row.item.wireKey
        if (key != null && (row.status == RowStatus.PASS || row.status == RowStatus.FAIL)) {
            key to (row.status == RowStatus.PASS)
        } else {
            null
        }
    }.toMap()
}

/** What the device reports to the server; [DeviceRegistration] sends it only when it changed. */
fun interface ChecklistSource {
    fun serverMap(): Map<String, Boolean>
}

/**
 * Evaluates the checklist on demand ([refresh]) and exposes the latest result as [state] (the widget badge
 * collects it). Call [refresh] on every app start and resume.
 */
class SetupChecklist(
    private val probe: SystemProbe,
    /** Run when Do Not Disturb access is seen granted: (re)creates the channels so bypass-DND can take hold. */
    private val onDndAccess: () -> Unit = {}
) : ChecklistSource {
    private val _state = MutableStateFlow(evaluate())
    val state: StateFlow<ChecklistState> = _state

    /** The same as [state], typed as a plain flow for consumers that only collect. */
    val flow: Flow<ChecklistState> get() = _state

    fun evaluate(): ChecklistState {
        val oem = OemSettings.forManufacturer(probe.manufacturer)
        if (probe.dndAccess() == true) onDndAccess()
        return ChecklistState(
            listOf(
                ChecklistRow(
                    ChecklistItem.NOTIFICATIONS,
                    both(probe.notificationPermission(), probe.notificationsEnabled())
                ),
                ChecklistRow(ChecklistItem.LOCK_SCREEN, status(probe.lockScreenNotifications())),
                ChecklistRow(ChecklistItem.MICROPHONE, status(probe.microphone())),
                ChecklistRow(ChecklistItem.FULL_SCREEN, status(probe.fullScreenIntent())),
                ChecklistRow(ChecklistItem.DND_ACCESS, status(probe.dndAccess())),
                ChecklistRow(ChecklistItem.URGENT_CHANNEL, status(probe.urgentChannelBypassesDnd())),
                ChecklistRow(ChecklistItem.BATTERY, status(probe.ignoringBatteryOptimizations())),
                ChecklistRow(
                    ChecklistItem.OEM_BACKGROUND,
                    if (oem.isEmpty()) RowStatus.INFO else RowStatus.UNKNOWN,
                    oem
                ),
                ChecklistRow(ChecklistItem.INSTALL_PACKAGES, status(probe.canInstallPackages())),
                askedRow(ChecklistItem.CALL_PHONE),
                askedRow(ChecklistItem.SEND_SMS),
                // Declared in the manifest; the services that use them arrive with the alert and talk PRs.
                ChecklistRow(ChecklistItem.FOREGROUND_SERVICES, RowStatus.INFO)
            )
        )
    }

    /** Red until granted, whether not yet asked, refused or restricted: each raises the badge. */
    private fun askedRow(item: ChecklistItem): ChecklistRow {
        val state = probe.asked(checkNotNull(item.asks).permission)
        return ChecklistRow(item, status(state == PermissionState.GRANTED), permission = state)
    }

    fun refresh(): ChecklistState = evaluate().also { _state.value = it }

    override fun serverMap(): Map<String, Boolean> = refresh().serverMap()

    private fun status(value: Boolean?): RowStatus = when (value) {
        true -> RowStatus.PASS
        false -> RowStatus.FAIL
        null -> RowStatus.UNKNOWN
    }

    /** Red if either is off; green only if both are known to be on. */
    private fun both(a: Boolean?, b: Boolean?): RowStatus = when {
        a == false || b == false -> RowStatus.FAIL
        a == true && b == true -> RowStatus.PASS
        else -> RowStatus.UNKNOWN
    }
}

/** One manufacturer-specific instruction (the OEM row of the table). */
data class OemSetting(@StringRes val title: Int, @StringRes val instructions: Int)

/** Data-driven per-manufacturer instructions. Empty for Google, whose Pixels need nothing extra. */
object OemSettings {
    private val samsung = listOf(OemSetting(R.string.oem_samsung_title, R.string.oem_samsung_text))
    private val xiaomi = listOf(
        OemSetting(R.string.oem_xiaomi_autostart_title, R.string.oem_xiaomi_autostart_text),
        OemSetting(R.string.oem_xiaomi_lock_title, R.string.oem_xiaomi_lock_text)
    )
    private val huawei = listOf(OemSetting(R.string.oem_huawei_title, R.string.oem_huawei_text))
    private val oppo = listOf(OemSetting(R.string.oem_oppo_title, R.string.oem_oppo_text))
    private val vivo = listOf(OemSetting(R.string.oem_vivo_title, R.string.oem_vivo_text))

    /** Keys are lower-case `Build.MANUFACTURER` values. */
    private val byManufacturer: Map<String, List<OemSetting>> = mapOf(
        "samsung" to samsung,
        "xiaomi" to xiaomi,
        "redmi" to xiaomi,
        "poco" to xiaomi,
        "huawei" to huawei,
        "honor" to huawei,
        "oppo" to oppo,
        "oneplus" to oppo,
        "realme" to oppo,
        "vivo" to vivo
    )

    fun forManufacturer(manufacturer: String): List<OemSetting> = byManufacturer[manufacturer.lowercase()].orEmpty()
}

/** The Settings page for each row (the deep link). Callers fall back to [appDetails] if it cannot be opened. */
object ChecklistLinks {
    // This is a sideloaded family app, not a Play listing: the Play policy behind BatteryLife does not apply.
    @SuppressLint("BatteryLife")
    fun intentFor(item: ChecklistItem, packageName: String): Intent = when (item) {
        ChecklistItem.NOTIFICATIONS, ChecklistItem.LOCK_SCREEN ->
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)

        ChecklistItem.MICROPHONE, ChecklistItem.OEM_BACKGROUND, ChecklistItem.FOREGROUND_SERVICES ->
            appDetails(packageName)

        // The app's info page: Permissions > Phone or SMS, and the "Allow restricted settings" menu item.
        ChecklistItem.CALL_PHONE, ChecklistItem.SEND_SMS -> appDetails(packageName)

        ChecklistItem.FULL_SCREEN ->
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, "package:$packageName".toUri())
            } else {
                appDetails(packageName)
            }

        ChecklistItem.DND_ACCESS -> Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS)

        ChecklistItem.URGENT_CHANNEL -> Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            .putExtra(Settings.EXTRA_CHANNEL_ID, AlertChannels.PAGE_URGENT)

        ChecklistItem.BATTERY ->
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, "package:$packageName".toUri())

        ChecklistItem.INSTALL_PACKAGES ->
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, "package:$packageName".toUri())
    }

    fun appDetails(packageName: String): Intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:$packageName".toUri())
}
