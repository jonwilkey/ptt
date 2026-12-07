package com.example.ptt.setup

import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import com.example.ptt.data.AlertSettings
import com.example.ptt.data.AlertSoundChoice
import com.example.ptt.data.AlertVibration
import com.example.ptt.data.NormalRepeat
import com.example.ptt.data.SettingsRepository
import com.example.ptt.data.UrgentGap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** A reader whose answer per URI the test sets; unknown URIs are readable. */
class FakeSoundReader(override val permission: String = "test.permission.READ_AUDIO") : SoundReader {
    val answers = mutableMapOf<String, SoundAccess>()
    val checked = mutableListOf<String>()

    override fun check(uri: String): SoundAccess {
        checked += uri
        return answers[uri] ?: SoundAccess.READABLE
    }
}

@OptIn(ExperimentalCoroutinesApi::class)
class AlertSettingsViewModelTest {
    @get:Rule
    val tmp = TemporaryFolder()
    private val reader = FakeSoundReader()
    private lateinit var repo: SettingsRepository
    private lateinit var vm: AlertSettingsViewModel

    @Before
    fun setUp() {
        Dispatchers.setMain(Dispatchers.Unconfined)
        val store = PreferenceDataStoreFactory.create { tmp.newFile("a${System.nanoTime()}.preferences_pb") }
        repo = SettingsRepository(store)
        vm = AlertSettingsViewModel(repo, reader)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private fun stored() = runBlocking { repo.alertSettings.first() }

    private fun waitFor(what: String, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 10_000
        while (!condition()) {
            check(System.currentTimeMillis() < deadline) { "timed out waiting for $what" }
            Thread.sleep(10)
        }
    }

    @Test
    fun eachSetterPersists() {
        vm.setNormalVibration(AlertVibration.OFF)
        vm.setNormalRepeat(NormalRepeat.of(55))
        vm.setUrgentVibration(AlertVibration.SHORT)
        vm.setUrgentGap(UrgentGap.of(7))
        waitFor("setters") {
            stored().let {
                it.normalVibration == AlertVibration.OFF && it.normalRepeat.intervalMs == 55_000L &&
                    it.urgentVibration == AlertVibration.SHORT && it.urgentGap.ms == 7_000L
            }
        }
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom("content://media/internal/audio/1"))
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Off)
        waitFor("sounds") {
            stored().normalSound == AlertSoundChoice.Custom("content://media/internal/audio/1") &&
                stored().urgentSound == AlertSoundChoice.Off
        }
        assertNull(vm.ui.value.message)
    }

    @Test
    fun urgentVibrationOffIsRefusedWhileTheSoundIsOff() {
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Off)
        waitFor("sound off") { stored().urgentSound == AlertSoundChoice.Off }
        vm.setUrgentVibration(AlertVibration.OFF)
        waitFor("message") { vm.ui.value.message == AlertMessage.URGENT_SILENT }
        assertEquals(AlertVibration.LONG, stored().urgentVibration)
        assertEquals(AlertSoundChoice.Off, stored().urgentSound)
    }

    @Test
    fun urgentSoundOffIsRefusedWhileTheVibrationIsOff() {
        vm.setUrgentVibration(AlertVibration.OFF)
        waitFor("vibration off") { stored().urgentVibration == AlertVibration.OFF }
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Off)
        waitFor("message") { vm.ui.value.message == AlertMessage.URGENT_SILENT }
        assertEquals(AlertSoundChoice.Default, stored().urgentSound)
        assertEquals(AlertVibration.OFF, stored().urgentVibration)
    }

    @Test
    fun normalMaySayOffForBoth() {
        vm.setNormalVibration(AlertVibration.OFF)
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Off)
        waitFor("both off") {
            val now = stored()
            now.normalSound == AlertSoundChoice.Off && now.normalVibration == AlertVibration.OFF
        }
        assertNull(vm.ui.value.message)
    }

    @Test
    fun resetRestoresEveryDefault() {
        vm.setNormalVibration(AlertVibration.LONG)
        vm.setNormalRepeat(NormalRepeat.ONCE)
        vm.setUrgentGap(UrgentGap.NONE)
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Off)
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Custom("content://media/internal/audio/2"))
        waitFor("changed") { stored() != AlertSettings() }
        vm.resetToDefaults()
        waitFor("reset") { stored() == AlertSettings() }
        assertEquals(30_000L, stored().normalRepeat.intervalMs)
        assertEquals(3_000L, stored().urgentGap.ms)
    }

    @Test
    fun anUnreadableSoundIsNotStoredAndKeepsThePreviousChoice() {
        val bad = "content://media/external/audio/9"
        reader.answers[bad] = SoundAccess.UNUSABLE
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom(bad))
        waitFor("message") { vm.ui.value.message == AlertMessage.SOUND_UNUSABLE }
        assertEquals(AlertSoundChoice.Default, stored().normalSound)
    }

    @Test
    fun aSoundNeedingPermissionIsStoredOnlyAfterItIsGrantedAndReadable() {
        val uri = "content://media/external/audio/5"
        reader.answers[uri] = SoundAccess.NEEDS_PERMISSION
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Custom(uri))
        waitFor("request") { vm.ui.value.permissionRequest == reader.permission }
        assertEquals(AlertSoundChoice.Default, stored().urgentSound)
        vm.permissionRequested()
        assertNull(vm.ui.value.permissionRequest)
        reader.answers[uri] = SoundAccess.READABLE
        vm.permissionResult(true)
        waitFor("stored") { stored().urgentSound == AlertSoundChoice.Custom(uri) }
    }

    @Test
    fun aDeniedPermissionKeepsThePreviousChoiceAndExplains() {
        val uri = "content://media/external/audio/5"
        reader.answers[uri] = SoundAccess.NEEDS_PERMISSION
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom(uri))
        waitFor("request") { vm.ui.value.permissionRequest != null }
        vm.permissionRequested()
        vm.permissionResult(false)
        waitFor("message") { vm.ui.value.message == AlertMessage.PERMISSION_DENIED }
        assertEquals(AlertSoundChoice.Default, stored().normalSound)
    }

    @Test
    fun leavingTheScreenClearsTheMessageAndThePermissionRequest() {
        vm.setUrgentVibration(AlertVibration.OFF)
        waitFor("vibration off") { stored().urgentVibration == AlertVibration.OFF }
        vm.soundPicked(AlertLevel.URGENT, AlertSoundChoice.Off)
        waitFor("message") { vm.ui.value.message == AlertMessage.URGENT_SILENT }
        vm.clearUi()
        assertNull(vm.ui.value.message)

        val uri = "content://media/external/audio/5"
        reader.answers[uri] = SoundAccess.NEEDS_PERMISSION
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom(uri))
        waitFor("request") { vm.ui.value.permissionRequest != null }
        vm.clearUi()
        assertNull(vm.ui.value.permissionRequest)
    }

    @Test
    fun aPendingPickSurvivesRecreationWhileThePermissionDialogIsUp() {
        val uri = "content://media/external/audio/5"
        reader.answers[uri] = SoundAccess.NEEDS_PERMISSION
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom(uri))
        waitFor("request") { vm.ui.value.permissionRequest != null }
        vm.permissionRequested()
        vm.clearUi() // the old composition is disposed on rotation
        reader.answers[uri] = SoundAccess.READABLE
        vm.permissionResult(true)
        waitFor("stored") { stored().normalSound == AlertSoundChoice.Custom(uri) }
    }

    @Test
    fun aGrantThatStillLeavesTheSoundUnreadableIsRefused() {
        val uri = "content://media/external/audio/5"
        reader.answers[uri] = SoundAccess.NEEDS_PERMISSION
        vm.soundPicked(AlertLevel.NORMAL, AlertSoundChoice.Custom(uri))
        waitFor("request") { vm.ui.value.permissionRequest != null }
        vm.permissionRequested()
        vm.permissionResult(true)
        waitFor("message") { vm.ui.value.message == AlertMessage.SOUND_UNUSABLE }
        assertEquals(AlertSoundChoice.Default, stored().normalSound)
    }
}
