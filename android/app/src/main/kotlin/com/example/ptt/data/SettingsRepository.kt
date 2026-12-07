package com.example.ptt.data

import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.core.stringSetPreferencesKey
import com.example.ptt.crypto.B64u
import com.example.ptt.crypto.TrustedAdmin
import com.example.ptt.net.EnrollmentState
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.runBlocking

/** Who this phone is, as the server told it at enrollment (the device name is the user's choice). */
data class DeviceProfile(val userId: String, val displayName: String, val admin: Boolean, val deviceName: String)

/**
 * What the last successful registration (`PUT /v1/devices/me`, or the enrollment itself) told the
 * server. The FCM token is kept only as a SHA-256 hash: it is just compared, never sent from here.
 */
data class RegistrationValues(
    val appVersion: String,
    val deviceName: String,
    val fcmTokenHash: String?,
    /** The setup checklist as last sent (snake_case key to pass/fail); empty when none was sent. */
    val checklist: Map<String, Boolean> = emptyMap()
)

/**
 * Non-secret settings in DataStore: where the server is, whether this device is enrolled or has to
 * enroll again, and the alert preferences (placeholders until the alert PR). The device token is
 * not here; see `DeviceTokenStore`.
 */
// One small accessor pair per stored setting.
@Suppress("TooManyFunctions")
class SettingsRepository(private val store: DataStore<Preferences>) : EnrollmentState {
    val serverUrlFlow: Flow<String?> = store.data.map { it[SERVER_URL] }
    val enrolled: Flow<Boolean> = store.data.map { it[ENROLLED] ?: false }
    val needsReenrollmentFlow: Flow<Boolean> = store.data.map { it[NEEDS_REENROLLMENT] ?: false }
    val urgentAlertMaxVolume: Flow<Boolean> = store.data.map { it[URGENT_MAX_VOLUME] ?: true }

    /**
     * True when the last setup-checklist run had a red row; the home-screen widget shows a badge for it. Kept across
     * [clearEnrollment]: the widget hides the badge while not enrolled, and the updater only rewrites it on a change.
     */
    val checklistRegressed: Flow<Boolean> = store.data.map { it[CHECKLIST_REGRESSED] ?: false }

    /** The newest `min_supported_version_code` the server reported (protocol section 14.5); 0 when none. */
    val minSupportedCode: Flow<Long> = store.data.map { it[MIN_SUPPORTED_CODE] ?: 0L }

    val profileFlow: Flow<DeviceProfile?> = store.data.map { it.toProfile() }

    suspend fun profile(): DeviceProfile? = store.data.first().toProfile()

    suspend fun saveProfile(profile: DeviceProfile) {
        store.edit {
            it[USER_ID] = profile.userId
            it[DISPLAY_NAME] = profile.displayName
            it[IS_ADMIN] = profile.admin
            it[DEVICE_NAME] = profile.deviceName
        }
    }

    /**
     * The admins the first roster must be signed by (the QR's admin list, or this device itself at
     * bootstrap). Ids and public keys only: the enrollment secret and code are never stored.
     */
    suspend fun trustAnchor(): List<TrustedAdmin> {
        val raw = store.data.first()[TRUST_ANCHOR].orEmpty()
        if (raw.isEmpty()) return emptyList()
        return raw.split(ANCHOR_SEPARATOR).map { entry ->
            val (id, key) = entry.split(ID_KEY_SEPARATOR)
            TrustedAdmin(id, B64u.decode(key))
        }
    }

    suspend fun setTrustAnchor(admins: List<TrustedAdmin>) {
        val raw = admins.joinToString(ANCHOR_SEPARATOR) { "${it.id}$ID_KEY_SEPARATOR${B64u.encode(it.ed25519)}" }
        store.edit { it[TRUST_ANCHOR] = raw }
    }

    suspend fun clearTrustAnchor() {
        store.edit { it.remove(TRUST_ANCHOR) }
    }

    @Suppress("ReturnCount")
    suspend fun lastRegistration(): RegistrationValues? {
        val prefs = store.data.first()
        val version = prefs[REG_APP_VERSION] ?: return null
        val name = prefs[REG_DEVICE_NAME] ?: return null
        return RegistrationValues(version, name, prefs[REG_FCM_HASH], decodeChecklist(prefs[REG_CHECKLIST]))
    }

    suspend fun setLastRegistration(values: RegistrationValues) {
        store.edit {
            it[REG_APP_VERSION] = values.appVersion
            it[REG_DEVICE_NAME] = values.deviceName
            if (values.fcmTokenHash == null) it.remove(REG_FCM_HASH) else it[REG_FCM_HASH] = values.fcmTokenHash
            it[REG_CHECKLIST] = encodeChecklist(values.checklist)
        }
    }

    /**
     * Ids of devices that were removed from the signed roster but whose `POST /v1/devices/{id}/revoke`
     * has not succeeded yet (docs/protocol.md section 6). Device ids only, nothing secret.
     */
    val pendingRevocationsFlow: Flow<Set<String>> = store.data.map { it[PENDING_REVOCATIONS].orEmpty() }

    suspend fun pendingRevocations(): Set<String> = store.data.first()[PENDING_REVOCATIONS].orEmpty()

    suspend fun addPendingRevocation(deviceId: String) {
        store.edit { it[PENDING_REVOCATIONS] = it[PENDING_REVOCATIONS].orEmpty() + deviceId }
    }

    suspend fun removePendingRevocation(deviceId: String) {
        store.edit { it[PENDING_REVOCATIONS] = it[PENDING_REVOCATIONS].orEmpty() - deviceId }
    }

    private fun encodeChecklist(map: Map<String, Boolean>): String =
        map.toSortedMap().entries.joinToString(ANCHOR_SEPARATOR) { "${it.key}=${if (it.value) "1" else "0"}" }

    private fun decodeChecklist(raw: String?): Map<String, Boolean> {
        if (raw.isNullOrEmpty()) return emptyMap()
        return raw.split(ANCHOR_SEPARATOR).associate { entry ->
            val (key, value) = entry.split("=")
            key to (value == "1")
        }
    }

    @Suppress("ReturnCount")
    private fun Preferences.toProfile(): DeviceProfile? {
        val userId = this[USER_ID] ?: return null
        val name = this[DISPLAY_NAME] ?: return null
        val device = this[DEVICE_NAME] ?: return null
        return DeviceProfile(userId, name, this[IS_ADMIN] ?: false, device)
    }

    override suspend fun serverUrl(): String? = store.data.first()[SERVER_URL]

    override suspend fun needsReenrollment(): Boolean = store.data.first()[NEEDS_REENROLLMENT] ?: false

    override fun markNeedsReenrollment() = runBlocking {
        store.edit { it[NEEDS_REENROLLMENT] = true }
        Unit
    }

    /**
     * Records a completed enrollment against [serverUrl] (validated by [ServerUrl.normalize]) and clears
     * the re-enroll flag.
     */
    suspend fun setEnrolled(serverUrl: String) {
        store.edit {
            it[SERVER_URL] = serverUrl
            it[ENROLLED] = true
            it[NEEDS_REENROLLMENT] = false
        }
    }

    /** Back to "not enrolled" (a reset, or before enrolling again). */
    suspend fun clearEnrollment(keepReenrollFlag: Boolean = false) {
        store.edit {
            it.remove(SERVER_URL)
            it[ENROLLED] = false
            it[NEEDS_REENROLLMENT] = keepReenrollFlag
            for (key in listOf(USER_ID, DISPLAY_NAME, DEVICE_NAME, TRUST_ANCHOR, REG_APP_VERSION, REG_DEVICE_NAME)) {
                it.remove(key)
            }
            it.remove(IS_ADMIN)
            it.remove(REG_FCM_HASH)
            it.remove(REG_CHECKLIST)
            it.remove(PENDING_REVOCATIONS)
        }
    }

    suspend fun setMinSupportedCode(code: Long) {
        store.edit { it[MIN_SUPPORTED_CODE] = code }
    }

    /** When the update check last heard from the server (epoch ms), or null. */
    suspend fun lastUpdateCheck(): Long? = store.data.first()[LAST_UPDATE_CHECK]

    suspend fun setLastUpdateCheck(epochMs: Long) {
        store.edit { it[LAST_UPDATE_CHECK] = epochMs }
    }

    suspend fun setChecklistRegressed(value: Boolean) {
        store.edit { it[CHECKLIST_REGRESSED] = value }
    }

    suspend fun setUrgentAlertMaxVolume(value: Boolean) {
        store.edit { it[URGENT_MAX_VOLUME] = value }
    }

    /** The stored alert settings as the user chose them; unknown or corrupt values read as the defaults. */
    val alertSettings: Flow<AlertSettings> = store.data.map { it.toAlertSettings() }

    suspend fun setNormalSound(value: AlertSoundChoice) {
        store.edit { it[NORMAL_SOUND] = value.encode() }
    }

    suspend fun setNormalVibration(value: AlertVibration) {
        store.edit { it[NORMAL_VIBRATION] = value.name }
    }

    suspend fun setNormalRepeat(value: NormalRepeat) {
        store.edit { it[NORMAL_REPEAT] = value.seconds.toString() }
    }

    suspend fun setUrgentSound(value: AlertSoundChoice) {
        store.edit { it[URGENT_SOUND] = value.encode() }
    }

    suspend fun setUrgentVibration(value: AlertVibration) {
        store.edit { it[URGENT_VIBRATION] = value.name }
    }

    suspend fun setUrgentGap(value: UrgentGap) {
        store.edit { it[URGENT_GAP] = value.seconds.toString() }
    }

    private fun Preferences.toAlertSettings(): AlertSettings {
        val defaults = AlertSettings()
        return AlertSettings(
            normalSound = decodeSound(this[NORMAL_SOUND]),
            normalVibration = decodeEnum(this[NORMAL_VIBRATION], defaults.normalVibration),
            normalRepeat = storedSeconds(this[NORMAL_REPEAT], LEGACY_REPEAT)?.let(NormalRepeat::of)
                ?: defaults.normalRepeat,
            urgentSound = decodeSound(this[URGENT_SOUND]),
            urgentVibration = decodeEnum(this[URGENT_VIBRATION], defaults.urgentVibration),
            urgentGap = storedSeconds(this[URGENT_GAP], LEGACY_GAP)?.let(UrgentGap::of) ?: defaults.urgentGap
        )
    }

    /** Decimal seconds, or a choice ADR 0017 stored by name ([legacy]); anything else is null. */
    private fun storedSeconds(text: String?, legacy: Map<String, Int>): Int? =
        text?.let { it.toIntOrNull() ?: legacy[it] }

    private companion object {
        val LEGACY_REPEAT = mapOf("ONCE" to 0, "EVERY_15_S" to 15, "EVERY_30_S" to 30, "EVERY_60_S" to 60)
        val LEGACY_GAP = mapOf("NONE" to 0, "S3" to 3, "S10" to 10)
        val NORMAL_SOUND = stringPreferencesKey("alert_normal_sound")
        val NORMAL_VIBRATION = stringPreferencesKey("alert_normal_vibration")
        val NORMAL_REPEAT = stringPreferencesKey("alert_normal_repeat")
        val URGENT_SOUND = stringPreferencesKey("alert_urgent_sound")
        val URGENT_VIBRATION = stringPreferencesKey("alert_urgent_vibration")
        val URGENT_GAP = stringPreferencesKey("alert_urgent_gap")
        val SERVER_URL = stringPreferencesKey("server_url")
        val ENROLLED = booleanPreferencesKey("enrolled")
        val NEEDS_REENROLLMENT = booleanPreferencesKey("needs_reenrollment")
        val USER_ID = stringPreferencesKey("user_id")
        val DISPLAY_NAME = stringPreferencesKey("display_name")
        val IS_ADMIN = booleanPreferencesKey("is_admin")
        val DEVICE_NAME = stringPreferencesKey("device_name")
        val TRUST_ANCHOR = stringPreferencesKey("trust_anchor")
        val REG_APP_VERSION = stringPreferencesKey("reg_app_version")
        val REG_DEVICE_NAME = stringPreferencesKey("reg_device_name")
        val REG_FCM_HASH = stringPreferencesKey("reg_fcm_hash")
        val REG_CHECKLIST = stringPreferencesKey("reg_checklist")
        val PENDING_REVOCATIONS = stringSetPreferencesKey("pending_revocations")
        const val ANCHOR_SEPARATOR = ","
        const val ID_KEY_SEPARATOR = ":"
        val MIN_SUPPORTED_CODE = longPreferencesKey("min_supported_code")
        val LAST_UPDATE_CHECK = longPreferencesKey("last_update_check")
        val CHECKLIST_REGRESSED = booleanPreferencesKey("checklist_regressed")
        val URGENT_MAX_VOLUME = booleanPreferencesKey("alert_urgent_max_volume")
    }
}
