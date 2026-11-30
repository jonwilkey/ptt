package com.example.ptt.setup

import androidx.activity.compose.setContent
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performSemanticsAction
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import com.example.ptt.MainActivity
import com.example.ptt.R
import com.example.ptt.data.AlertSettings
import com.example.ptt.data.AlertSoundChoice
import com.example.ptt.data.AlertVibration
import com.example.ptt.data.SettingsRepository
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class AlertSettingsScreenTest {
    @get:Rule
    val tmp = TemporaryFolder()

    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    @Before
    fun unconfinedMain() = Dispatchers.setMain(Dispatchers.Unconfined)

    @After
    fun resetMain() = Dispatchers.resetMain()

    private fun str(id: Int, vararg args: Any) = compose.activity.getString(id, *args)

    private lateinit var repo: SettingsRepository

    private fun start(reader: FakeSoundReader = FakeSoundReader()) {
        repo = SettingsRepository(PreferenceDataStoreFactory.create { tmp.newFile("s.preferences_pb") })
        val vm = AlertSettingsViewModel(repo, reader)
        compose.activity.setContent { AlertSettingsScreen(onBack = {}, viewModel = vm) }
    }

    private fun click(description: String) = compose.onNodeWithContentDescription(description)
        .performSemanticsAction(SemanticsActions.OnClick)

    private fun awaitStored(what: String, condition: (AlertSettings) -> Boolean) {
        val deadline = System.nanoTime() + 10_000_000_000L
        while (!condition(runBlocking { repo.alertSettings.first() })) {
            check(System.nanoTime() < deadline) { "$what was not stored" }
            compose.waitForIdle()
            Thread.sleep(50)
        }
    }

    @Test
    fun showsTheDefaultsAndAVibrationChangePersists() {
        start()

        compose.onNodeWithText(str(R.string.alerts_normal_heading)).assertExists()
        compose.onNodeWithText(str(R.string.alerts_urgent_heading)).assertExists()
        // Both levels start on their default sound.
        compose.onAllNodesWithText(str(R.string.alerts_sound, str(R.string.alerts_sound_default)))
            .assertCountEquals(2)
        compose.onNodeWithText(str(R.string.alerts_repeat_30)).assertExists()
        compose.onNodeWithText(str(R.string.alerts_gap_3)).assertExists()
        compose.onNodeWithText(str(R.string.alerts_reset)).performScrollTo().assertExists()
        compose.onNodeWithText(str(R.string.back)).performScrollTo().assertExists()

        click(str(R.string.alerts_cd_normal_vibration, str(R.string.alerts_vibration_off)))
        awaitStored("vibration") { it.normalVibration == AlertVibration.OFF }
        assertEquals(AlertVibration.LONG, runBlocking { repo.alertSettings.first().urgentVibration })
        assertEquals(AlertSettings().urgentGap, runBlocking { repo.alertSettings.first().urgentGap })
    }

    @Test
    fun theSoundRowOffAndDefaultStoreAndCustomSelectsChoose() {
        start()
        val off = str(R.string.alerts_sound_off)
        val default = str(R.string.alerts_sound_default)
        val choose = str(R.string.alerts_sound_choose)
        compose.onNodeWithContentDescription(str(R.string.alerts_cd_normal_sound, default)).assertIsSelected()

        click(str(R.string.alerts_cd_normal_sound, off))
        awaitStored("normal off") { it.normalSound == AlertSoundChoice.Off }
        compose.onNodeWithContentDescription(str(R.string.alerts_cd_normal_sound, off)).assertIsSelected()

        click(str(R.string.alerts_cd_normal_sound, default))
        awaitStored("normal default") { it.normalSound == AlertSoundChoice.Default }

        runBlocking { repo.setNormalSound(AlertSoundChoice.Custom("content://media/external/audio/7")) }
        val chooseNormal = str(R.string.alerts_cd_normal_sound, choose)
        compose.waitUntil(5_000) {
            compose.onAllNodesWithContentDescription(chooseNormal).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithContentDescription(chooseNormal).assertIsSelected()
        compose.onNodeWithContentDescription(str(R.string.alerts_cd_urgent_sound, default)).assertIsSelected()
    }

    @Test
    fun urgentSoundOffIsRefusedViaTheSegmentWhileVibrationIsOff() {
        start()
        click(str(R.string.alerts_cd_urgent_vibration, str(R.string.alerts_vibration_off)))
        awaitStored("urgent vibration") { it.urgentVibration == AlertVibration.OFF }

        click(str(R.string.alerts_cd_urgent_sound, str(R.string.alerts_sound_off)))
        compose.waitUntil(5_000) {
            compose.onAllNodesWithText(str(R.string.alerts_urgent_silent)).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText(str(R.string.alerts_urgent_silent)).performScrollTo().assertExists()
        assertEquals(AlertSoundChoice.Default, runBlocking { repo.alertSettings.first().urgentSound })
    }
}
