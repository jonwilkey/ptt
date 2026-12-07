package com.example.ptt.data

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import com.example.ptt.crypto.TrustedAdmin
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SettingsRepositoryTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private fun repo() = SettingsRepository(
        PreferenceDataStoreFactory.create { tmp.newFile("s${System.nanoTime()}.preferences_pb") }
    )

    @Test
    fun startsNotEnrolled() = runBlocking {
        val s = repo()
        assertNull(s.serverUrl())
        assertFalse(s.enrolled.first())
        assertFalse(s.needsReenrollment())
        assertTrue(s.urgentAlertMaxVolume.first())
    }

    @Test
    fun enrollmentRoundTripAndReenrollFlag() = runBlocking {
        val s = repo()
        s.setEnrolled("https://ptt.example.com")
        assertEquals("https://ptt.example.com", s.serverUrl())
        assertTrue(s.enrolled.first())

        s.markNeedsReenrollment()
        assertTrue(s.needsReenrollment())
        // Marking does not forget the server or the enrolled state: re-enrollment decides that.
        assertEquals("https://ptt.example.com", s.serverUrl())

        s.setEnrolled("https://ptt.example.com")
        assertFalse(s.needsReenrollment())

        s.clearEnrollment()
        assertNull(s.serverUrl())
        assertFalse(s.enrolled.first())
    }

    @Test
    fun alertPlaceholders() = runBlocking {
        val s = repo()
        s.setUrgentAlertMaxVolume(false)
        assertFalse(s.urgentAlertMaxVolume.first())
    }

    @Test
    fun profileTrustAnchorAndRegistrationRoundTripAndAreCleared() = runBlocking {
        val s = repo()
        assertNull(s.profile())
        assertTrue(s.trustAnchor().isEmpty())
        assertNull(s.lastRegistration())

        s.saveProfile(DeviceProfile("u", "Sam", true, "Sam phone"))
        val id = "c3e9a7f1-5d2b-4b84-a6e0-9f1c8d3b2a57"
        s.setTrustAnchor(
            listOf(TrustedAdmin(id, ByteArray(32) { 5 }), TrustedAdmin(id.reversed(), ByteArray(32) { 6 }))
        )
        s.setLastRegistration(RegistrationValues("0.2.0", "Sam phone", "abc"))
        assertEquals(DeviceProfile("u", "Sam", true, "Sam phone"), s.profile())
        assertEquals(listOf(id, id.reversed()), s.trustAnchor().map { it.id })
        assertTrue(s.trustAnchor()[1].ed25519.contentEquals(ByteArray(32) { 6 }))
        assertEquals(RegistrationValues("0.2.0", "Sam phone", "abc"), s.lastRegistration())

        s.clearTrustAnchor()
        assertTrue(s.trustAnchor().isEmpty())
        s.clearEnrollment()
        assertNull(s.profile())
        assertNull(s.lastRegistration())
    }

    @Test(timeout = 60_000)
    fun checklistRegressionIsStoredAndSurvivesUnenrolling() = runBlocking {
        val s = repo()
        assertFalse(s.checklistRegressed.first())
        s.setChecklistRegressed(true)
        assertTrue(s.checklistRegressed.first())
        s.clearEnrollment()
        assertTrue(s.checklistRegressed.first())
        s.setChecklistRegressed(false)
        assertFalse(s.checklistRegressed.first())
    }

    @Test
    fun alertSettingsDefaultToTodaysBehaviour() = runBlocking {
        val d = repo().alertSettings.first()
        assertEquals(AlertSoundChoice.Default, d.normalSound)
        assertEquals(AlertVibration.SHORT, d.normalVibration)
        assertEquals(30_000L, d.normalRepeat.intervalMs)
        assertEquals(AlertSoundChoice.Default, d.urgentSound)
        assertEquals(AlertVibration.LONG, d.urgentVibration)
        assertEquals(3_000L, d.urgentGap.ms)
        assertEquals(longArrayOf(0, 200, 120, 200).toList(), d.normalVibration.pattern.toList())
        assertEquals(longArrayOf(0, 900, 300, 900, 300, 900).toList(), d.urgentVibration.pattern.toList())
    }

    @Test
    fun alertSettingsRoundTrip() = runBlocking {
        val s = repo()
        val picked = AlertSoundChoice.Custom("content://media/internal/audio/media/42")
        s.setNormalSound(picked)
        s.setNormalVibration(AlertVibration.LONG)
        s.setNormalRepeat(NormalRepeat.ONCE)
        s.setUrgentSound(AlertSoundChoice.Off)
        s.setUrgentVibration(AlertVibration.SHORT)
        s.setUrgentGap(UrgentGap.of(7))
        assertEquals(
            AlertSettings(
                picked,
                AlertVibration.LONG,
                NormalRepeat.ONCE,
                AlertSoundChoice.Off,
                AlertVibration.SHORT,
                UrgentGap.of(7)
            ),
            s.alertSettings.first()
        )
        assertNull(s.alertSettings.first().normalRepeat.intervalMs)
        assertEquals(7_000L, s.alertSettings.first().urgentGap.ms)
        s.setNormalSound(AlertSoundChoice.Off)
        s.setNormalRepeat(NormalRepeat.of(45))
        s.alertSettings.first().let {
            assertEquals(AlertSoundChoice.Off, it.normalSound)
            assertEquals(45_000L, it.normalRepeat.intervalMs)
        }
    }

    private suspend fun storedAs(repeat: String, gap: String): AlertSettings {
        val store = PreferenceDataStoreFactory.create { tmp.newFile("r${System.nanoTime()}.preferences_pb") }
        store.edit {
            it[stringPreferencesKey("alert_normal_repeat")] = repeat
            it[stringPreferencesKey("alert_urgent_gap")] = gap
        }
        return SettingsRepository(store).alertSettings.first()
    }

    @Test
    fun repeatsStoredByAdr0017NamesKeepTheirMeaning() = runBlocking {
        mapOf("ONCE" to null, "EVERY_15_S" to 15_000L, "EVERY_30_S" to 30_000L, "EVERY_60_S" to 60_000L)
            .forEach { (name, ms) ->
                assertEquals(name, ms, storedAs(repeat = name, gap = "S3").normalRepeat.intervalMs)
            }
        mapOf("NONE" to 0L, "S3" to 3_000L, "S10" to 10_000L)
            .forEach { (name, ms) -> assertEquals(name, ms, storedAs(repeat = "ONCE", gap = name).urgentGap.ms) }
    }

    @Test
    fun storedSecondsOffTheSliderClampOrSnapToTheNearestStep() = runBlocking {
        storedAs(repeat = "600", gap = "99").let {
            assertEquals(60_000L, it.normalRepeat.intervalMs)
            assertEquals(10_000L, it.urgentGap.ms)
        }
        storedAs(repeat = "-5", gap = "-1").let {
            assertNull(it.normalRepeat.intervalMs)
            assertEquals(0L, it.urgentGap.ms)
        }
        assertEquals(10_000L, storedAs(repeat = "12", gap = "3").normalRepeat.intervalMs)
        assertEquals(15_000L, storedAs(repeat = "13", gap = "3").normalRepeat.intervalMs)
    }

    @Test
    fun corruptAlertSettingsReadAsDefaults() = runBlocking {
        val store = PreferenceDataStoreFactory.create { tmp.newFile("c${System.nanoTime()}.preferences_pb") }
        store.edit {
            it[stringPreferencesKey("alert_normal_sound")] = "uri:"
            it[stringPreferencesKey("alert_normal_vibration")] = "BUZZ"
            it[stringPreferencesKey("alert_normal_repeat")] = ""
            it[stringPreferencesKey("alert_urgent_sound")] = "garbage"
            it[stringPreferencesKey("alert_urgent_vibration")] = "long"
            it[stringPreferencesKey("alert_urgent_gap")] = "S99"
        }
        assertEquals(AlertSettings(), SettingsRepository(store).alertSettings.first())
    }

    @Test
    fun urgentSoundOffWithVibrationOffIsSanitisedToTheUrgentDefaults() {
        val silent = AlertSettings(
            normalSound = AlertSoundChoice.Off,
            normalVibration = AlertVibration.OFF,
            urgentSound = AlertSoundChoice.Off,
            urgentVibration = AlertVibration.OFF,
            urgentGap = UrgentGap.NONE
        )
        val e = silent.effective()
        assertEquals(AlertSoundChoice.Default, e.urgentSound)
        assertEquals(AlertVibration.LONG, e.urgentVibration)
        // Only the urgent sound/vibration are repaired; everything else is as chosen.
        assertEquals(AlertSoundChoice.Off, e.normalSound)
        assertEquals(UrgentGap.NONE, e.urgentGap)
        // Either one on is a valid urgent alert and is left alone.
        val soundOnly = silent.copy(urgentSound = AlertSoundChoice.Default)
        assertEquals(soundOnly, soundOnly.effective())
        val vibrationOnly = silent.copy(urgentVibration = AlertVibration.SHORT)
        assertEquals(vibrationOnly, vibrationOnly.effective())
    }
}
